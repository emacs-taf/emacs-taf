;;; etaf-org-views.el --- Org document, section, heading, hero and block dispatch views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view rendering module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-theme)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-state)
(require 'etaf-org-typeset)
(require 'etaf-org-assets)
(require 'etaf-org-model)
(require 'etaf-org-views-inline)
(require 'etaf-org-views-blocks)
(require 'etaf-org-views-code)
(require 'etaf-org-views-chrome)
(require 'etaf-org-env)

(defun etaf-org--view-env (env)
  "Return ENV with `:render-block' bound to `etaf-org--block-view'."
  (if (plist-get env :render-block)
      env
    (plist-put (copy-sequence env) :render-block #'etaf-org--block-view)))

(defun etaf-org--block-to-node (block type &optional derived)
  "Wrap parsed BLOCK into an `etaf-org-node' of TYPE with optional DERIVED."
  (let* ((raw-children (or (plist-get block :children) (plist-get block :blocks)))
         (children
          (mapcar (lambda (ch)
                    (cond
                     ((etaf-org-node-p ch) ch)
                     ((and (listp ch) (eq (plist-get ch :type) 'marker-child))
                      (etaf-org-node-create
                       :type (plist-get ch :node-type)
                       :attrs (plist-get ch :attrs)
                       :children (plist-get ch :blocks)
                       :source (plist-get ch :source)
                       :line (plist-get ch :line-start)
                       :block ch))
                     (t ch)))
                  raw-children)))
    (etaf-org-node-create
     :type type
     :attrs (plist-get block :attrs)
     :derived derived
     :children children
     :source (or (plist-get block :source) (plist-get block :raw-content))
     :block block
     :line (plist-get block :line-start)
     :errors (plist-get block :errors))))

(defun etaf-org--special-or-dynamic-view (block env)
  "Render a `special-block' or `dynamic-block' via the unified node registry."
  (let* ((btype (plist-get block :type))
         (raw-lname (downcase (or (plist-get block :name) "")))
         (lname (pcase raw-lname
                  ("hint" "tip")
                  ("success" "tip")
                  ("attention" "warning")
                  ("error" "danger")
                  (_ raw-lname)))
         (node-type (or (plist-get block :node-type)
                        (car (etaf-org--definition-by-name lname))))
         (features (plist-get env :features))
         (containers-ok (if (eq btype 'dynamic-block)
                            (plist-get features :dynamic-widgets)
                          (plist-get features :containers))))
    (cond
     ;; Registered container / widget (e.g. note, card, tabs, org-query, kanban...).
     ((and node-type
           (or containers-ok
               (member lname '("note" "info" "tip" "hint" "important" "success"
                               "warning" "attention" "caution" "danger" "error"))))
      (let* ((node (etaf-org--block-to-node block node-type))
             (node-env (etaf-org--make-node-env node block env)))
        (etaf-org--paint node node-env)))
     ;; Native Org dynamic blocks (`clocktable' / `columnview'): render inner Org blocks!
     ((and (eq btype 'dynamic-block) (member lname '("clocktable" "columnview")))
      (etaf-node 'column
                 (list :width 'stretch :item-gap '(lh 0))
                 (cons (etaf-node 'text (list :color (etaf-org--color env :muted)
                                              :font-family (etaf-org--mono))
                                  (list (format "动态块 · %s" lname)))
                       (etaf-org--block-views (plist-get block :blocks) env))))
     ;; Unregistered special-block: neutral frame rendering inner Org blocks.
     ((eq btype 'special-block)
      (etaf-node 'column
                 (list :width 'stretch :item-gap '(lh 1)
                       :background-color (etaf-org--color env :panel)
                       :border (etaf-org--hairline env)
                       :padding '((lh 1) (ch 2)))
                 (cons (etaf-node 'text
                                  (list :color (etaf-org--color env :muted)
                                        :font-family (etaf-org--mono))
                                  (list (upcase lname)))
                       (etaf-org--block-views (plist-get block :blocks) env))))
     ;; Unregistered dynamic-block fallback.
     (t
      (etaf-node 'column
                 (list :width 'stretch :item-gap '(lh 0)
                       :background-color (etaf-org--color env :panel)
                       :border (etaf-org--hairline env)
                       :padding '((lh 1) (ch 2)))
                 (delq nil
                       (list
                        (etaf-node 'text (list :color (etaf-org--color env :muted))
                                   (list (format "未求值的动态块：%s" lname)))
                        (if (plist-get block :blocks)
                            (etaf-node 'column (list :width 'stretch :item-gap '(lh 1))
                                       (etaf-org--block-views (plist-get block :blocks) env))
                          (when-let* ((text (plist-get block :text)))
                            (etaf-node 'text (list :color (etaf-org--color env :faint)
                                                   :font-family (etaf-org--mono))
                                       (list text)))))))))))

(defun etaf-org--include-card-view (block env)
  "Render native `#+INCLUDE:' BLOCK using L1 `:asset-data' when available."
  (let ((data (plist-get block :asset-data)))
    (cond
     ((plist-get data :error)
      (etaf-org--failure-view env (format "#+INCLUDE: %s" (plist-get block :target))
                              (plist-get data :error)))
     ((and (plist-get data :ok) (memq (plist-get data :kind) '(src example)))
      (etaf-org--code-block-view
       (list :type 'src-block
             :lang (plist-get data :lang)
             :text (plist-get data :content)
             :start-line (plist-get data :start-line))
       env nil
       (list :title (format "INCLUDE · %s" (plist-get data :rel))
             :line-numbers t :copy t)))
     ((and (plist-get data :ok) (eq (plist-get data :kind) 'quote))
      (etaf-node 'box
                 (list :width 'stretch :background-color (etaf-org--color env :quote-bg)
                       :border-left (list '(px 2) 'solid (etaf-org--color env :quote-bar))
                       :padding '((lh 1) (ch 2)) :wrap-mode 'word)
                 (list (etaf-node 'text (list :color (etaf-org--color env :ink))
                                  (list (or (plist-get data :content) ""))))))
     ((and (plist-get data :ok) (plist-get data :blocks))
      (etaf-node 'column
                 (list :width 'stretch :item-gap '(lh 1)
                       :border-left (list '(px 2) 'solid (etaf-org--color env :accent))
                       :padding-left '(ch 2))
                 (cons (etaf-node 'text (list :color (etaf-org--color env :muted))
                                  (list (format "↪ INCLUDE：%s" (plist-get block :target))))
                       (etaf-org--block-views (plist-get data :blocks) env))))
     (t
      (etaf-org--file-card (list :path (plist-get block :target) :label "包含文件") env)))))

(defun etaf-org--paint-block-as-node (block type derived env)
  "Wrap BLOCK as node TYPE with DERIVED attrs and paint in ENV."
  (let* ((node (etaf-org--block-to-node block type derived))
         (node-env (etaf-org--make-node-env node block env)))
    (etaf-org--paint node node-env)))

(defun etaf-org--src-block-dispatch-view (block env)
  "Render `src-block' BLOCK via custom renderer, typeset figure or code node."
  (let* ((lang (downcase (or (plist-get block :lang) "")))
         (custom (cdr (assoc lang etaf-org-src-renderers)))
         (custom-view (when (functionp custom) (funcall custom block env))))
    (cond
     (custom-view custom-view)
     ((plist-get block :picture)
      (etaf-org--typeset-figure
       (pcase lang ("mermaid" 'mermaid) ("svg" 'svg) (_ 'diagram))
       (plist-get block :picture) env nil (plist-get block :caption)
       (plist-get block :picture-pixels)))
     (t
      (let* ((hargs (plist-get block :header-args))
             (tangle (or (plist-get hargs :tangle)
                         (cdr (assoc ":tangle" hargs)))))
        (etaf-org--paint-block-as-node
         block 'src
         (list :language lang
               :tangled (and tangle (not (equal tangle "no")) t)
               :has-results (and (plist-get block :results) t))
         env))))))

(defun etaf-org--babel-call-view (block env)
  "Render a `#+CALL:' BABEL-CALL block with optional results in ENV."
  (let ((res (plist-get block :results)))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0) :translate 'no
           :background-color (etaf-org--color env :panel)
           :border (etaf-org--hairline env))
     (delq nil
           (list
            (etaf-node 'box (list :width 'stretch :padding '((lh 1) (ch 2)))
                       (list (etaf-node 'text (list :color (etaf-org--color env :muted))
                                        (list (format "%s：%s%s"
                                                      (if res "调用" "未执行的调用")
                                                      (or (plist-get block :name) "")
                                                      (or (plist-get block :args) ""))))))
            (when res (etaf-org--render-results-view res env t)))))))

(defun etaf-org--block-view (block env)
  "Return the View of BLOCK in ENV, or nil when nothing renders."
  (let* ((env (etaf-org--view-env env))
         (hidden (plist-get env :hidden)))
    (pcase (plist-get block :type)
      ('paragraph
       (if-let* ((media (plist-get block :media)))
           (etaf-org--media-card
            (plist-put (copy-sequence media) :caption (plist-get block :caption)) env)
         (etaf-org--runs-box (plist-get block :inlines) env)))
      ('list (etaf-org--list-view block env))
      ('table
       (etaf-org--paint-block-as-node
        block 'table
        (list :number (plist-get block :derived-number)
              :columns (plist-get block :columns)
              :rows (length (plist-get block :rows))
              :has-formula (and (plist-get block :tblfm) t))
        env))
      ('src-block (etaf-org--src-block-dispatch-view block env))
      ('example-block (etaf-org--code-block-view block env "example"))
      ('results (etaf-org--render-results-view block env))
      ('fixed-width
       (etaf-node 'box (list :width 'stretch :wrap-mode 'char :translate 'no
                             :font-family (etaf-org--mono)
                             :color (etaf-org--color env :muted))
                  (list (etaf-node 'text nil (list (or (plist-get block :text) ""))))))
      ('quote-block
       (etaf-org--paint-block-as-node
        block 'quote
        (list :has-attribution (and (plist-get block :attribution) t))
        env))
      ((or 'special-block 'dynamic-block)
       (etaf-org--special-or-dynamic-view block env))
      ('center-block
       (let ((cenv (plist-put (copy-sequence env) :text-align 'center)))
         (etaf-node 'column (list :width 'stretch :cross-align 'center :item-gap '(lh 1))
                    (etaf-org--block-views (plist-get block :blocks) cenv))))
      ('verse-block (etaf-org--verse-view block env))
      ('comment-block
       (when hidden
         (etaf-node 'box (list :width 'stretch
                               :background-color (etaf-org--color env :panel)
                               :padding '((lh 1) (ch 2)))
                    (list (etaf-node 'text (list :color (etaf-org--color env :faint)
                                                 :font-family (etaf-org--mono))
                                     (list (or (plist-get block :text) "")))))))
      ('export-block
       (etaf-org--code-block-view
        block env (format "export %s" (or (plist-get block :backend) ""))))
      ('comment
       (when hidden
         (etaf-node 'text (list :color (etaf-org--color env :faint)
                                :font-family (etaf-org--mono))
                    (list (or (plist-get block :text) "")))))
      ('keyword
       (when (and hidden (not (plist-get block :attached)))
         (etaf-node 'text (list :color (etaf-org--color env :faint)
                                :font-family (etaf-org--mono))
                    (list (format "#+%s: %s" (plist-get block :key)
                                  (plist-get block :value))))))
      ('horizontal-rule (etaf-org--rule env 1))
      ((or 'latex-environment 'display-math)
       (etaf-org--paint-block-as-node
        block 'math
        (list :number (plist-get block :derived-number)
              :environment (plist-get block :env))
        env))
      ('babel-call (etaf-org--babel-call-view block env))
      ('toc-directive (etaf-org--toc-directive-view block env))
      ('print-bibliography (etaf-org--print-bibliography-view env))
      ('include-card (etaf-org--include-card-view block env))
      ('drawer
       (etaf-org--paint-block-as-node
        block 'drawer
        (list :name (plist-get block :name)
              :has-clock (and (stringp (plist-get block :text))
                              (string-match-p "CLOCK:" (plist-get block :text))))
        env))
      ('footnote-def nil)
      (_ nil))))

(defun etaf-org--block-views (blocks env)
  "Return the list of Views for BLOCKS in ENV."
  (let (views)
    (dolist (block blocks)
      (when-let* ((view (etaf-org--block-view block env)))
        (push view views)))
    (nreverse views)))

;;; ---------------------------------------------------------------------------
;;; Headline & Section Components
;;; ---------------------------------------------------------------------------

(defun etaf-org--heading-show-rule-p (hnode henv level env)
  "Return non-nil when headline HNODE at LEVEL should draw an underline rule."
  (let ((style-rule-set (plist-member (etaf-org-node-attrs hnode) :rule))
        (style-rule (etaf-org-attr henv :rule)))
    (cond
     ((not (null style-rule)) t)
     ((and (null style-rule)
           (cl-some (lambda (e)
                      (and (etaf-org--selector-matches-p (car e) hnode)
                           (assq :rule (cdr e))))
                    etaf-org-styles))
      nil)
     (style-rule-set style-rule)
     (t (and (plist-get env :heading-underline) (<= level 2))))))

(defun etaf-org--heading-badges (section state env todo kind priority title-box)
  "Build left-hand headline badge and title list for SECTION at STATE."
  (let ((fold-pill
         (when (memq state '(folded children))
           (let ((n (length (etaf-org-section-children section)))
                 (sid (etaf-org-section-id section)))
             (etaf-org--leaf-button
              env
              (if (> n 0) (format "⋯ %d 子节" n) "⋯ 已折叠")
              (lambda () (etaf-org--act env :toggle sid))
              :color (etaf-org--color env :muted)
              :background (etaf-org--color env :panel2)
              :help "展开此章节（z）")))))
    (delq nil
          (list
           (when todo (etaf-org--keyword-chip todo kind env section))
           (when priority (etaf-org--priority-box priority env))
           (when (etaf-org-section-commented section)
             (etaf-node 'text (list :color (etaf-org--color env :muted)
                                    :background-color (etaf-org--color env :panel))
                        '(" 注释 ")))
           (when (etaf-org-section-archived section)
             (etaf-node 'text (list :color (etaf-org--color env :muted)
                                    :background-color (etaf-org--color env :hold-soft))
                        '(" 归档 ")))
           (when (etaf-org-section-excluded section)
             (etaf-node 'text (list :color (etaf-org--color env :muted)
                                    :background-color (etaf-org--color env :panel))
                        '(" 不导出 ")))
           title-box
           fold-pill))))

(defun etaf-org--heading-view (section state env)
  "Return the headline row of SECTION at STATE in ENV."
  (let* ((hnode (etaf-org--headline-node section))
         (henv (etaf-org--make-node-env hnode nil env nil section))
         (level (max 1 (etaf-org-section-level section)))
         (number (etaf-org-section-number section))
         (prefix (or (etaf-org-attr henv :prefix) ""))
         (style-color (etaf-org-attr henv :color))
         (style-weight (or (etaf-org-attr henv :font-weight) 'bold))
         (show-rule (etaf-org--heading-show-rule-p hnode henv level env))
         (accent-word (etaf-org-attr henv :accent))
         (accent-bar (when (and accent-word (not (eq accent-word 'neutral)))
                       (etaf-org-accent henv accent-word)))
         (doc-opts (plist-get (plist-get env :document) :options))
         (todo (and (if (plist-member doc-opts :todo) (plist-get doc-opts :todo) t)
                    (etaf-org-section-todo section)))
         (kind (etaf-org--keyword-kind todo (plist-get env :todo-keywords)))
         (priority (and (if (plist-member doc-opts :priority) (plist-get doc-opts :priority) t)
                        (etaf-org-section-priority section)))
         (cookie (and (if (plist-member doc-opts :stat) (plist-get doc-opts :stat) t)
                      (etaf-org-section-cookie section)))
         (tags (and (plist-get env :show-tags) (etaf-org-section-tags section)))
         (hsize (etaf-org--heading-size level env))
         (ink (or (and (stringp style-color) (not (string-empty-p style-color))
                       (not (equal style-color "heading")) style-color)
                  (etaf-org--color env (etaf-org--heading-ink level))))
         (label (format "第 %d 级标题：%s%s" level
                        (if todo (concat todo " ") "")
                        (etaf-org-section-title-plain section)))
         (prefix-str (concat prefix
                             (if (and number (not (string-empty-p number)))
                                 (concat number " ") "")))
         (title-nodes (append
                       (unless (string-empty-p prefix-str)
                         (list (etaf-node 'text
                                          ;; font-size-allow: document heading typography
                                          (list :font-size hsize :font-weight style-weight
                                                :color (etaf-org--color env :muted))
                                          (list prefix-str))))
                       (etaf-org--inline-nodes
                        (etaf-org-section-title-inlines section) env
                        (list :font-size hsize :font-weight style-weight :color ink))))
         (title-box (etaf-node 'box
                               (list :flex-basis '(ch 0) :flex-grow 1
                                     :min-width '(ch 12) :wrap-mode 'word)
                               title-nodes))
         (left (etaf-org--heading-badges section state env todo kind priority title-box))
         (right (delq nil
                      (list
                       (when cookie
                         (etaf-node 'text (list :color (etaf-org--color env :muted)
                                                :font-family (etaf-org--mono))
                                    (list cookie)))
                       (when tags (etaf-org--tags-view tags env)))))
         (measure (max 24 (or (plist-get env :width) 88)))
         (left-min (min (max 16 (- measure 4)) (max 24 (floor (* measure 0.62)))))
         (row (etaf-node 'flex
                         (append
                          (list :width 'stretch :justify-content 'space-between
                                :align-items 'start :flex-wrap 'wrap :gap '((lh 0) (ch 1)))
                          (when show-rule
                            (list :border-bottom (list '(px 1) 'solid
                                                       (etaf-org--color env :heading-rule))
                                  :padding-bottom '(lh 0)))
                          (when accent-bar
                            (list :border-left (list '(px 2) 'solid accent-bar)
                                  :padding-left '(ch 1))))
                         (delq nil
                               (list
                                (etaf-node 'flex
                                           (list :flex-basis '(ch 0) :flex-grow 1 :flex-shrink 1
                                                 :min-width (list 'ch left-min)
                                                 :align-items 'start :gap '((lh 0) (ch 1)))
                                           left)
                                (when right
                                  (etaf-node 'flex
                                             (list :flex-shrink 0 :align-items 'center
                                                   :justify-content 'end :gap '((lh 0) (ch 1)))
                                             right)))))))
    (etaf-node 'column
               (list :width 'stretch
                     :ref (etaf-org--section-ref (etaf-org-section-id section))
                     :id (concat "org-section-" (etaf-org-section-id section))
                     :padding-top (etaf-org--heading-gap env level)
                     :aria-label label)
               (list row))))

(defun etaf-org--block-may-breakout-p (block)
  "Return non-nil when BLOCK can symmetrically break out wider than measure."
  (when (listp block)
    (let ((btype (plist-get block :type)))
      (or (eq btype 'table)
          (and (eq btype 'src-block) (plist-get block :picture))))))

(defun etaf-org--outer-max-width (env)
  "Return document outer max column width, allowing symmetric wide breakout."
  (let* ((width (max 24 (or (plist-get env :width) 92)))
         (vp (plist-get env :viewport-width))
         (gutter etaf-org--measure-gutter))
    (if (and (integerp vp) (> vp (+ width 8)))
        (min 148 (max width (- vp (* 2 gutter))))
      width)))

(etaf-define-component etaf-org-block (&key session block slot)
  "Render one published body BLOCK (or reactive SLOT) of SESSION.
When SLOT is provided, reads its `:cell' and `:state' refs so editing or
interacting with one block repaints only that block."
  :render
  (let* ((cur-block (if slot (etaf-value (plist-get slot :cell)) block))
         (override (when-let* ((ov-ref (and slot (plist-get slot :override))))
                     (etaf-value ov-ref)))
         (base-env (etaf-org--env session))
         (env (if slot
                  (plist-put (plist-put (copy-sequence base-env)
                                        :block-state (plist-get slot :state))
                             :slot slot)
                base-env))
         (measure (max 24 (or (plist-get env :width) 92)))
         (outer-max (etaf-org--outer-max-width env))
         (breakout-p (and (> outer-max measure)
                          (etaf-org--block-may-breakout-p cur-block)))
         (cap-w (if breakout-p outer-max measure)))
    (cond
     (override
      (etaf-node 'box (list :width 'stretch :max-width (list 'ch measure))
                 (list override)))
     (cur-block
      (when-let* ((view (etaf-org--block-view cur-block env)))
        (let ((lstart (plist-get cur-block :line-start))
              (skey (and slot (plist-get slot :key))))
          (etaf-node 'box
                     (append
                      (list :width 'stretch
                            :max-width (list 'ch cap-w))
                      (when lstart
                        (list :id (format "org-line-%d-%s" lstart (or skey "b")))))
                     (list view)))))
     (t nil))))

(etaf-define-component etaf-org-section
    (&key section fold session body children)
  "Render one headline SECTION with its own fold cell and filter check."
  :render
  (let* ((env (etaf-org--view-env (etaf-org--env session)))
         (filter (plist-get env :filter))
         (measure (max 24 (or (plist-get env :width) 92))))
    (when (or (null filter)
              (not (fboundp 'etaf-org--section-matches-filter-p))
              (etaf-org--section-matches-filter-p section filter))
      (let* ((state (etaf-value fold))
             (open (eq state 'open))
             (hidden (plist-get env :hidden))
             (hdef (etaf-org-node-definition 'headline))
             (heading-view
              (etaf-node
               'box (list :width 'stretch :max-width (list 'ch measure))
               (list
                (if (and hdef
                         (or (plist-get hdef :overridden)
                             (plist-get hdef :default-view))
                         (plist-get hdef :view))
                    (let* ((hnode (etaf-org--headline-node section))
                           (henv (etaf-org--make-node-env hnode nil env nil section)))
                      (etaf-org--paint hnode henv))
                  (etaf-org--heading-view section state env)))))
             (views (list heading-view)))
        (when (not (eq state 'folded))
          (when-let* ((meta-strip (etaf-org--section-meta-view section env hidden)))
            (push (etaf-node 'box (list :width 'stretch :max-width (list 'ch measure))
                             (list meta-strip))
                  views)))
        (when open
          (when body
            (push (etaf-node 'column
                             (list :width 'stretch :cross-align 'center
                                   :item-gap '(lh 1)
                                   :padding-top '(lh 1))
                             body)
                  views)))
        (when (and children (not (eq state 'folded)))
          (dolist (child children)
            (push child views)))
        (etaf-node 'column
                   (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                   (nreverse views))))))

;;; ---------------------------------------------------------------------------
;;; Document chrome: Hero, TOC (inline & docked rail), Filter, Peek, Lightbox
;;; ---------------------------------------------------------------------------

(defun etaf-org--hero-view (document env)
  "Return the title hero block of DOCUMENT in ENV."
  (let* ((title (or (plist-get document :title)
                    (plist-get env :fallback-title)
                    "Org 文档"))
         (subtitle (plist-get document :subtitle))
         (author (plist-get document :author))
         (date (plist-get document :date))
         (modified (plist-get env :modified))
         (keywords (plist-get document :keywords))
         (filetags (plist-get document :filetags))
         (meta-parts (delq nil
                           (list (when (and author (not (string-empty-p author)))
                                   (format "作者 %s" author))
                                 (when (and date (not (string-empty-p date)))
                                   (format "日期 %s" date))
                                 (when (and modified (not (string-empty-p modified)))
                                   modified))))
         (byline (string-join meta-parts "  ·  "))
         (degraded (plist-get document :degraded)))
    (etaf-node 'column
               (list :width 'stretch :item-gap '(lh 1))
               (delq nil
                     (list
                      (etaf-node 'text
                                 (append
                                  (list :color (etaf-org--color env :heading)
                                        :font-weight 'bold)
                                  (unless (plist-get env :line-grid)
                                    ;; font-size-allow: document heading typography
                                    (list :font-size (etaf-org--scaled 2.2))))
                                 (list title))
                      (when (and subtitle (not (string-empty-p subtitle)))
                        (etaf-node 'text
                                   (list :color (etaf-org--color env :muted))
                                   (list subtitle)))
                      (when (or keywords filetags)
                        (etaf-node 'flex
                                   (list :width 'stretch
                                         :gap '((lh 0) (ch 1))
                                         :align-items 'center
                                         :flex-wrap 'wrap)
                                   (append
                                    (mapcar (lambda (keyword)
                                              (etaf-node 'etaf-ui-tag
                                                         (list :text keyword :variant 'neutral)
                                                         nil))
                                            keywords)
                                    (mapcar (lambda (tag)
                                              (etaf-node 'etaf-ui-tag
                                                         (list :text (concat "#" tag) :variant 'neutral)
                                                         nil))
                                            filetags))))
                      (when (not (string-empty-p byline))
                        (etaf-node 'text
                                   (list :color (etaf-org--color env :muted))
                                   (list byline)))
                      (when (> (or degraded 0) 0)
                        (etaf-org--chip env (format "%d 处已降级" degraded) :warn :warn-soft)))))))

(defun etaf-org--cap-measure (view width)
  "Wrap VIEW inside a WIDTH-capped stretch box when VIEW is non-nil."
  (when view
    (etaf-node 'box (list :width 'stretch :max-width (list 'ch width))
               (list view))))

(defun etaf-org--view-document (document env)
  "Return the mounted reading View of DOCUMENT in ENV."
  (let* ((env (etaf-org--view-env env))
         (width (max 24 (or (plist-get env :width) 92)))
         (outer-max (etaf-org--outer-max-width env))
         (gutter etaf-org--measure-gutter)
         (background (plist-get env :background))
         (session (plist-get env :session))
         (standalone (or (null session)
                         (not (plist-member session :standalone))
                         (plist-get session :standalone)))
         (sections (plist-get document :section-entries))
         (preamble (cl-remove-if
                    (lambda (entry)
                      (memq (plist-get (plist-get entry :block) :type)
                            '(keyword footnote-def)))
                    (plist-get document :preamble-entries)))
         (main-column
          (etaf-node 'column
                     (list :width 'stretch
                           :cross-align 'center
                           :max-width (list 'ch (+ outer-max (* 2 gutter)))
                           :overflow 'hidden
                           :padding (list (list 'lh 1) (list 'ch gutter))
                           :color (etaf-org--color env :ink))
                     (delq nil
                           (append
                            (list (etaf-org--cap-measure
                                   (etaf-org--filter-bar-view document env) width)
                                  (etaf-org--cap-measure
                                   (etaf-org--hero-view document env) width)
                                  (etaf-org--spacer 2)
                                  (etaf-org--cap-measure
                                   (etaf-org--toc-view document env) width)
                                  (when preamble
                                    (etaf-node 'column
                                               (list :width 'stretch :cross-align 'center
                                                     :item-gap '(lh 1))
                                               (mapcar (lambda (entry) (plist-get entry :view))
                                                       preamble))))
                            (mapcar (lambda (entry) (plist-get entry :view)) sections)
                            (list (etaf-org--cap-measure
                                   (etaf-org--footnotes-view document env) width))))))
         (overlay-layer
          (etaf-node 'etaf-org--overlay-layer
                     (list :key 'etaf-org-overlays
                           :session session
                           :env env)
                     nil))
         (help-text "上下方向键按行滚动；TAB 切换控件，RET 激活；c 开关目录侧窗，T 切换主题，/ 筛选，z/Z 折叠，H 隐含内容，K 速览，: 命令面板，? 快捷键；改键请定制 etaf-org-keys。"))
    (etaf-node 'column
               (append (list :width '(vw 100) :cross-align 'center
                             :aria-label "Org 预览"
                             :help help-text)
                       (when standalone
                         (list :region '(:id org-document :label "文档正文" :key "t" :direct t)
                               :on-direction
                               (lambda (direction)
                                 (pcase direction
                                   ('down
                                    (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                                      (etaf-scroll-viewport rt 1))
                                    'handled)
                                   ('up
                                    (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                                      (etaf-scroll-viewport rt -1))
                                    'handled)
                                   (_ 'release)))))
                       (when background (list :background-color background)))
               (list main-column overlay-layer))))

(provide 'etaf-org-views)
;;; etaf-org-views.el ends here
