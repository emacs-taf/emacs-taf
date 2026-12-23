;;; etaf-md-views.el --- Views of the markdown previewer -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Presentation layer of `etaf-md'.  The document body comes from the shared
;; `etaf-doc-markdown' renderer; this module owns the front-matter header,
;; block-to-node adapter, keyed `etaf-md-block' component, measured reading
;; column, and floating link-preview / overlay layer.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md-theme)
(require 'etaf-md-env)
(require 'etaf-md-media)

(declare-function etaf-md--base-env "etaf-md-model" (session))
(declare-function etaf-md--env "etaf-md-model" (session))
(declare-function etaf-md--block-marker "etaf-md-splice" (block))
(declare-function etaf-md--block-empty-p "etaf-md-splice" (block &optional text))
(declare-function etaf-md--card-env "etaf-md-model" (session env scope))
(declare-function etaf-md--read "etaf-md-model" (session key))
(declare-function etaf-md--write "etaf-md-model" (session key value))

(defconst etaf-md--alert-labels
  '((note . "笔记") (tip . "提示") (important . "重要")
    (warning . "警告") (caution . "小心"))
  "Chinese labels of the GitHub alert kinds, for ENV's `:alert-labels'.")

(defconst etaf-md--meta-labels
  '(("author" . "作者") ("date" . "日期") ("version" . "版本")
    ("license" . "许可") ("status" . "状态"))
  "Front matter keys shown in the document header, with their labels.")

(defconst etaf-md--measure-gutter 2
  "Character cells kept blank on each side of the reading measure.")

(defun etaf-md--meta-tags (meta)
  "Return the tag list of front matter META."
  (let ((raw (cdr (assoc "tags" meta))))
    (when (and raw (not (string-empty-p raw)))
      (let ((cleaned (replace-regexp-in-string "[][]" "" raw)))
        (delq nil
              (mapcar (lambda (item)
                        (let ((trimmed (string-trim item)))
                          (unless (string-empty-p trimmed) trimmed)))
                      (split-string cleaned ",")))))))

(defun etaf-md--stamp-meta (text key meta-spans)
  "Stamp TEXT with `:source-span' for front-matter KEY from META-SPANS."
  (let ((span (and meta-spans (cdr (assoc key meta-spans)))))
    (if span (etaf-doc-span-propertize text span) text)))

(defun etaf-md--meta-node (document env)
  "Return the document header for DOCUMENT's front matter, or nil.
Stamps front-matter title and label values with `:source-span' provenance."
  (let* ((meta (plist-get document :meta))
         (meta-spans (plist-get document :meta-spans))
         (raw-title (cdr (assoc "title" meta)))
         (title (and raw-title (etaf-md--stamp-meta raw-title "title" meta-spans)))
         (tags (etaf-md--meta-tags meta))
         (labels (mapconcat
                  #'identity
                  (delq nil
                        (mapcar
                         (lambda (key)
                           (let ((value (cdr (assoc key meta))))
                             (when (and value (not (string-empty-p value)))
                               (format "%s %s"
                                       (cdr (assoc key etaf-md--meta-labels))
                                       (etaf-md--stamp-meta value key meta-spans)))))
                         '("author" "date" "version" "license" "status")))
                  "  ·  ")))
    (when title
      (etaf-node 'column
                 (list :width 'stretch :item-gap '(lh 1))
                 (append
                  (list
                   (etaf-node 'text
                              (list :font-weight 'bold
                                    :font-size 2.2
                                    :color (etaf-md--env-color env :heading))
                              (list title)))
                  (when tags
                    (list
                     (etaf-node 'flex
                                (list :width 'stretch :gap '((lh 0) (ch 1)))
                                (mapcar (lambda (tag)
                                          (etaf-node 'etaf-tag
                                                     (list :text tag :variant 'neutral)
                                                     nil))
                                        tags))))
                  (when (and labels (not (string-empty-p labels)))
                    (list (etaf-node 'text
                                     (list :color (etaf-md--env-color env :muted))
                                     (list labels)))))))))

(defun etaf-md--spacer (&optional lines)
  "Return an empty spacer Box LINES lines tall."
  (etaf-node 'box (list :height (list 'lh (or lines 1))) nil))

(defun etaf-md--divider (&optional label)
  "Return a horizontal divider View, optionally labeled."
  (etaf-node 'etaf-divider (list :orientation 'horizontal :label label) nil))

;;; ---------------------------------------------------------------------------
;;; Block-to-node adapter
;;; ---------------------------------------------------------------------------

(defun etaf-md--inlines-text (inlines)
  "Return INLINES as the plain text they spell."
  (mapconcat
   (lambda (inline)
     (cond ((eq (plist-get inline :type) 'footnote-ref)
            (format "[%s]" (or (plist-get inline :number)
                               (plist-get inline :label)
                               "")))
           ((plist-get inline :text))
           (t (or (etaf-md--inlines-text (plist-get inline :children))
                  ""))))
   inlines ""))

(defun etaf-md--block-text (block)
  "Return BLOCK's plain text."
  (or (plist-get block :text)
      (etaf-md--inlines-text (plist-get block :children))
      ""))

(defun etaf-md--item-text (item)
  "Return list ITEM's own line as plain text."
  (let ((paragraph
         (seq-find (lambda (child) (eq (plist-get child :type) 'paragraph))
                   (plist-get item :children))))
    (if paragraph
        (or (etaf-md--inlines-text (plist-get paragraph :children))
            (etaf-md--block-text paragraph))
      "")))

(defun etaf-md--list-item-nodes (items depth)
  "Return ITEMS as child nodes at DEPTH."
  (cl-loop
   for item in items
   collect
   (etaf-md-node-create
    :type 'list-item
    :attrs (list :text (etaf-md--item-text item) :depth depth)
    :block item
    :children
    (cl-loop
     for child in (plist-get item :children)
     when (eq (plist-get child :type) 'list)
     append (etaf-md--list-item-nodes (plist-get child :items) (1+ depth))))))

(defun etaf-md--table-row-nodes (rows aligns header)
  "Return table ROWS as child nodes, the HEADER row marked."
  (cl-loop
   for row in rows
   for index from 0
   collect
   (etaf-md-node-create
    :type 'table-row
    :attrs (list :header (and header (zerop index)))
    :children
    (cl-loop
     for cells in row
     for align in aligns
     collect (etaf-md-node-create
              :type 'cell
              :attrs (list :text (etaf-md--inlines-text cells)
                           :align align)
              :block (list :type 'paragraph :children cells
                           :text (etaf-md--inlines-text cells)))))))

(defun etaf-md--node-for-block (block)
  "Return BLOCK as a node, or nil for a block that paints no content."
  (pcase (plist-get block :type)
    ('container
     (etaf-md-node-create
      :type (intern (plist-get block :name))
      :attrs (plist-get block :attrs)
      :children (delq nil (mapcar #'etaf-md--node-for-block
                                  (plist-get block :children)))
      :source (plist-get block :source)
      :block block))
    ('list
     (etaf-md-node-create
      :type 'list
      :block block
      :children (etaf-md--list-item-nodes (plist-get block :items) 0)))
    ('table
     (etaf-md-node-create
      :type 'table-block
      :block block
      :children (etaf-md--table-row-nodes
                 (cons (plist-get block :header) (plist-get block :rows))
                 (plist-get block :aligns) t)))
    ('code-block
     (etaf-md-node-create
      :type 'code-block
      :attrs (list :language (plist-get block :lang))
      :block block))
    (_ (etaf-md-node-create :type (plist-get block :type) :block block))))

(defun etaf-md--figure-block-p (block)
  "Return non-nil when BLOCK is drawn as its own picture."
  (pcase (plist-get block :type)
    ('code-block (equal (plist-get block :lang) "mermaid"))
    ('math (and (plist-get block :display) t))))

(defun etaf-md--block-needs-width-p (block)
  "Return non-nil when BLOCK's own VDOM depends on available column width."
  (when (listp block)
    (let ((type (plist-get block :type)))
      (cond
       ((memq type '(table html-block)) t)
       ((eq type 'paragraph)
        (cl-some (lambda (child)
                   (let ((ctype (plist-get child :type)))
                     (or (memq ctype '(image html))
                         (and (eq ctype 'link)
                              (cl-some (lambda (sub)
                                         (memq (plist-get sub :type) '(image html)))
                                       (plist-get child :children))))))
                 (plist-get block :children)))
       ((etaf-md--figure-block-p block) t)
       ((eq type 'blockquote)
        (cl-some #'etaf-md--block-needs-width-p (plist-get block :children)))
       ((eq type 'list)
        (cl-some (lambda (item)
                   (cl-some #'etaf-md--block-needs-width-p
                            (plist-get item :children)))
                 (plist-get block :items)))
       (t nil)))))

;;; ---------------------------------------------------------------------------
;;; Block component & measured layout
;;; ---------------------------------------------------------------------------

(defun etaf-md--container-view (session env block &optional slot)
  "Return the view BLOCK's definition gives it, under SESSION and ENV."
  (let* ((node (etaf-md--node-for-block block))
         (paint-env (etaf-md-env-create
                     :session session
                     :node node
                     :width nil
                     :palette (plist-get env :palette)
                     :theme (plist-get env :theme)
                     :block block
                     :slot slot
                     :root-begin (plist-get block :begin))))
    (etaf-md--paint node paint-env)))

(defun etaf-md--heading-ref (id)
  "Return the host ref symbol naming the heading box with anchor ID."
  (when (and (stringp id) (not (string-empty-p id)))
    (intern (format "etaf-md-heading-%s" id))))

(defun etaf-md--wrap-heading (block view)
  "Attach a host ref to VIEW when BLOCK is a heading with an anchor id."
  (let ((ref (and view
                  (eq (plist-get block :type) 'heading)
                  (etaf-md--heading-ref (plist-get block :id)))))
    (if ref
        (etaf-node 'box (list :ref ref :width 'stretch) (list view))
      view)))

(defun etaf-md--char-width ()
  "Return the active frame/display cell width in pixels."
  (or (plist-get (etaf-display-metrics) :char-width)
      (frame-char-width)))

(defun etaf-md--measured-view (width cell-width view &optional key)
  "Return VIEW laid out in a reading column capped at WIDTH cells."
  (etaf-node 'box
             (append (when key (list :key key))
                     (list :width 'stretch
                           :max-width (list 'px (* width cell-width))))
             (list view)))

(defun etaf-md--measured-column (width cell-width views &optional key)
  "Return a centered column of VIEWS capped at WIDTH cells."
  (etaf-node 'column
             (append (when key (list :key key))
                     (list :width 'stretch
                           :max-width (list 'px (* width cell-width))
                           :cross-align 'center
                           :item-gap '(lh 0)))
             views))

(defun etaf-md--wrap-block-width (block view session env)
  "Center wide BLOCK (table or figure) at SESSION's prose or wide figure budget."
  (when view
    (let ((type (plist-get block :type)))
      (cond
       ((eq type 'table)
        (etaf-node 'column
                   (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                   (list view)))
       ((etaf-md--figure-block-p block)
        (let* ((width (etaf-md--read session :width))
               (locked (plist-get env :width-locked))
               (figure (or (plist-get env :figure-width) width))
               (cap (if locked width (max width figure))))
          (etaf-node 'column
                     (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
                     (list (etaf-md--measured-view cap (etaf-md--char-width) view)))))
       (t view)))))

(etaf-define-component etaf-md-block (&key session slot cell)
  "Render one published markdown block of SESSION owned by stable SLOT."
  :render
  (let* ((block (etaf-value cell))
         (need-w (etaf-md--block-needs-width-p block))
         (raw-env (if need-w
                      (etaf-md--env session)
                    (etaf-md--base-env session)))
         (env (etaf-md--card-env session raw-env slot))
         (rendered
          (cond
           ((null block) nil)
           ((eq (plist-get block :type) 'container)
            (etaf-md--container-view session env block slot))
           ((etaf-md--block-empty-p block)
            (etaf-node 'text
                       (list :color (etaf-md--env-color env :muted)
                             :font-family (face-attribute 'fixed-pitch :family nil t))
                       (list (etaf-md--block-marker block))))
           ((eq (plist-get block :type) 'table)
            (let* ((table-max (if (plist-get env :width-locked)
                                  (plist-get env :width)
                                (or (plist-get env :figure-width)
                                    (plist-get env :width))))
                   (table-env (if table-max
                                  (plist-put (copy-sequence env) :table-max-width table-max)
                                env)))
              (etaf-doc-markdown-view-block block table-env)))
           (t (etaf-md--wrap-heading
               block (etaf-doc-markdown-view-block block env))))))
    (etaf-md--wrap-block-width block rendered session env)))

(defun etaf-md--raw-viewport-columns (session)
  "Return SESSION's current canvas/window width in columns, or nil."
  (let* ((buffer (plist-get session :buffer))
         (window (and (buffer-live-p buffer) (get-buffer-window buffer t)))
         (rt (or (etaf-current-runtime)
                 (and (buffer-live-p buffer)
                      (etaf-runtime-for-buffer buffer))))
         (canvas-cols (when (and rt (etaf-runtime-mounted-p rt))
                        (let ((cols (etaf-canvas-columns rt)))
                          (and (integerp cols) (> cols 0) cols)))))
    (or canvas-cols
        (and (window-live-p window) (window-body-width window))
        (etaf-md--read session :viewport-width))))

(defun etaf-md--page-widths (session width)
  "Return `(MEASURE . FIGURE)' columns for SESSION's page, capped at WIDTH."
  (let* ((raw-cols (etaf-md--raw-viewport-columns session))
         (gutter etaf-md--measure-gutter)
         (available (if (and (integerp raw-cols) (> raw-cols 0))
                        (max 24 (- raw-cols (* 2 gutter)))
                      width)))
    (cons (min width available) available)))

(defun etaf-md--block-view (session slot ref cell block trailing widths)
  "Return the keyed outer box + Component call for BLOCK under stable SLOT."
  (ignore block widths)
  (etaf-node 'box
             (append (list :key slot :ref ref :width 'stretch)
                     (when (and (integerp trailing) (> trailing 0))
                       (list :margin-bottom (list 'lh trailing))))
             (list (etaf-node 'etaf-md-block
                              (list :key slot :session session
                                    :slot slot :cell cell)
                              nil))))

;;; ---------------------------------------------------------------------------
;;; Document layout & overlays
;;; ---------------------------------------------------------------------------

(defun etaf-md--memoized-hero (session meta meta-spans env)
  "Return memoized front-matter header box for META, META-SPANS and ENV, or nil."
  (let ((cached (plist-get session :hero-cache))
        (key (cons meta meta-spans)))
    (if (and cached (equal (car cached) key) (eq (cadr cached) env))
        (cddr cached)
      (let* ((hero (and meta (etaf-md--meta-node
                              (list :meta meta :meta-spans meta-spans) env)))
             (node (when hero
                     (etaf-node 'box (list :key 'etaf-md-hero :width 'stretch)
                                (list hero)))))
        (plist-put session :hero-cache (cons key (cons env node)))
        node))))

(defun etaf-md--memoized-footnotes (session footnotes env)
  "Return memoized footnotes column for FOOTNOTES and ENV, or nil."
  (let* ((fn-env
          (if (and footnotes
                   (cl-some (lambda (fn)
                              (cl-some #'etaf-md--block-needs-width-p
                                       (plist-get fn :children)))
                            footnotes))
              (etaf-md--env session)
            env))
         (cached (plist-get session :footnotes-cache)))
    (if (and cached (equal (car cached) footnotes) (eq (cadr cached) fn-env))
        (cddr cached)
      (let ((node (when footnotes
                    (etaf-node 'column
                               (list :width 'stretch :cross-align 'center
                                     :item-gap '(lh 0))
                               (append
                                (list (etaf-md--spacer)
                                      (etaf-md--divider "脚注")
                                      (etaf-md--spacer))
                                (etaf-doc-markdown-view-blocks
                                 footnotes (etaf-md--card-env
                                            session fn-env 'footnotes)))))))
        (plist-put session :footnotes-cache (cons footnotes (cons fn-env node)))
        node))))

(defun etaf-md--link-preview-card (session preview env)
  "Return the floating `etaf-dialog' peek view for active PREVIEW in SESSION."
  (let* ((title (or (plist-get preview :title) "预览"))
         (kind (plist-get preview :kind))
         (body (or (plist-get preview :body) ""))
         (open-fn (plist-get preview :on-open))
         (muted (etaf-md--env-color env :muted))
         (close-fn (lambda () (etaf-md--write session :link-preview nil))))
    (etaf-node
     'etaf-dialog
     (list :open t
           :title (if kind (format "%s · %s" title kind) title)
           :width '(ch 60) :compact t :close-label "关闭"
           :on-close close-fn
           :keys (list (list "K" close-fn "关闭链接预览")))
     (delq nil
           (list
            (etaf-node 'box (list :width 'stretch :max-height '(lh 8)
                                  :overflow 'scroll :wrap-mode 'word)
                       (list (etaf-node 'text (list :color muted) (list body))))
            (when (functionp open-fn)
              (etaf-node 'flex (list :width 'stretch :padding-top '(lh 1))
                         (list
                          (etaf-node 'etaf-button
                                     (list :label "打开目标 →" :variant 'primary
                                           :on-press
                                           (lambda ()
                                             (etaf-md--write session :link-preview nil)
                                             (funcall open-fn)))
                                     nil)))))))))

(etaf-define-component etaf-md--overlay-layer (&key session env)
  "Isolated overlay host subscribing to `:link-preview' and `:lightbox'."
  :render
  (let* ((preview (etaf-md--read session :link-preview))
         (lightbox (etaf-md--read session :lightbox))
         (children (delq nil
                         (list (when preview
                                 (etaf-md--link-preview-card session preview env))
                               (when lightbox
                                 (etaf-md--lightbox-view session lightbox))))))
    (when children
      (etaf-node 'fragment nil children))))

(defun etaf-md--group-body-views (items block-views width cell-width)
  "Group consecutive prose blocks under shared measured columns."
  (if (null items)
      (when block-views
        (list (etaf-md--measured-column width cell-width block-views
                                        'etaf-md-run-default)))
    (let ((out nil) (run nil) (run-key nil))
      (cl-labels
          ((flush-run ()
             (when run
               (push (etaf-md--measured-column
                      width cell-width (nreverse run)
                      (format "etaf-md-run-%s" run-key))
                     out)
               (setq run nil run-key nil))))
        (dolist (item items)
          (pcase-let ((`(,slot ,wide-p ,view) item))
            (if wide-p
                (progn (flush-run) (push view out))
              (unless run-key (setq run-key slot))
              (push view run))))
        (flush-run))
      (nreverse out))))

(defun etaf-md--view-document (session structure env)
  "Return the reading View of SESSION's page STRUCTURE rendered in ENV."
  (let* ((width (etaf-md--read session :width))
         (background (plist-get env :background))
         (meta (plist-get structure :meta))
         (meta-spans (plist-get structure :meta-spans))
         (leading (or (plist-get structure :leading) 0))
         (items (plist-get structure :items))
         (block-views (plist-get structure :views))
         (footnotes (plist-get structure :footnotes))
         (cell-width (etaf-md--char-width))
         (hero-box (etaf-md--memoized-hero session meta meta-spans env))
         (leading-box
          (cond
           ((and (null block-views) (null hero-box))
            (etaf-node 'box
                       (list :key 'etaf-md-leading-blanks :width 'stretch
                             :height (list 'lh (max 1 leading)))
                       (list (etaf-node 'text nil (list " ")))))
           ((> leading 0)
            (etaf-node 'box
                       (list :key 'etaf-md-leading-blanks :width 'stretch
                             :height (list 'lh leading))
                       nil))))
         (chrome-views (append (when hero-box (list hero-box))
                               (when leading-box (list leading-box))))
         (fn-view (etaf-md--memoized-footnotes session footnotes env))
         (body-children (etaf-md--group-body-views items block-views width cell-width))
         (page-children
          (append
           (when chrome-views
             (list (etaf-md--measured-column width cell-width chrome-views
                                             'etaf-md-chrome)))
           (list (etaf-node 'column
                            (list :key 'etaf-md-body :width 'stretch
                                  :cross-align 'center :item-gap '(lh 0))
                            body-children))
           (when fn-view
             (list (etaf-md--measured-view width cell-width fn-view
                                           'etaf-md-footnotes)))))
         (overlay-layer
          (etaf-node 'etaf-md--overlay-layer
                     (list :key 'etaf-md-overlays :session session :env env)
                     nil))
         (reading-column
          (etaf-node 'column
                     (list :width 'stretch :cross-align 'center
                           :padding (list (list 'lh 1) (list 'ch etaf-md--measure-gutter))
                           :item-gap '(lh 0)
                           :color (etaf-md--env-color env :ink))
                     page-children))
         (help-text
          "上下方向键按行滚动；TAB 切换链接与控件，RET 激活；T 开关目录侧窗，S 开关遮罩，K 预览光标处链接，? 查看快捷键；改键请定制 etaf-md-keys。"))
    (etaf-node 'column
               (append (list :width '(vw 100) :cross-align 'center
                             :aria-label "Markdown 预览"
                             :help help-text)
                       (when (plist-get session :standalone)
                         (list :region '(:id md-document :label "文档正文" :key "t" :direct t)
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
               (list reading-column overlay-layer))))

(provide 'etaf-md-views)
;;; etaf-md-views.el ends here
