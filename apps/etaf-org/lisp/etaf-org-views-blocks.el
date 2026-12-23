;;; etaf-org-views-blocks.el --- Media, table, list, drawer, quote, verse and math views -*- lexical-binding: t; -*-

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
(require 'etaf-org-env)
(require 'etaf-org-views-inline)

(declare-function etaf-ui-color-legible "etaf-ui" (color background &optional ratio))
(declare-function etaf-ui-color-contrast "etaf-ui" (first second))

(defun etaf-org--media-card (media env)
  "Return an `etaf-media-card' View for Org MEDIA in ENV."
  (let* ((path (plist-get media :path))
         (remote-url (plist-get media :remote-url))
         (kind (or (plist-get media :kind) 'image))
         (exists (and (plist-get media :exists) t))
         (playable (if (plist-member media :playable)
                       (and (plist-get media :playable) t)
                     :auto))
         (caption (plist-get media :caption))
         (alt (plist-get media :alt))
         (attrs (plist-get media :attrs))
         (base-cols (max 8 (- (or (plist-get env :width) 92) 4)))
         (base-rows (or (plist-get env :image-max-rows) 24))
         (col-cap (etaf-org--attr-columns (plist-get attrs :width) env))
         (row-cap (etaf-org--attr-rows (plist-get attrs :height)))
         (max-cols (if col-cap (min base-cols col-cap) base-cols))
         (max-rows (if row-cap (min base-rows row-cap) base-rows))
         (size (when (and (plist-get media :width) (plist-get media :height))
                 (cons (plist-get media :width) (plist-get media :height))))
         (duration (plist-get media :duration))
         (session (plist-get env :session))
         (vref (plist-get env :video-active-ref))
         (vh-fn (plist-get env :video-handle))
         (card-key (when (eq kind 'video) (or path remote-url)))
         (handle (when (and card-key (functionp vh-fn))
                   (funcall vh-fn card-key)))
         (playing (if (and (eq kind 'video) (etaf-ref-p vref))
                      (and (equal card-key (etaf-value vref)) t)
                    :uncontrolled))
         (missing-label (when (and (eq kind 'image) (not exists) (not remote-url))
                          (format "图片不可用：%s"
                                  (if (and (stringp path) (not (string-empty-p path)))
                                      (file-name-nondirectory path)
                                    "未知路径"))))
         (open-viewer-at
          (lambda (&optional start-pos)
            (cond
             ((and (not exists) (not (memq kind '(video audio))))
              (etaf-org--act env :open (or remote-url path "")))
             ((and session (fboundp 'etaf-org--activate-media))
              (etaf-org--activate-media
               session kind (or path remote-url)
               (or caption alt) (eq kind 'animation) start-pos))
             (t
              (etaf-org--act env :open-file (or path remote-url))))))
         (open-viewer (lambda () (funcall open-viewer-at nil)))
         (open-external
          (lambda ()
            (if (etaf-doc-cache-http-url-p (or remote-url path))
                (etaf-org--act env :open (or remote-url path))
              (etaf-org--act env :open-file (or path remote-url)))))
         (on-toggle-play
          (when (and (eq kind 'video) (etaf-ref-p vref))
            (lambda ()
              (etaf-set-value vref (if (equal card-key (etaf-value vref)) nil card-key))))))
    (etaf-node
     'etaf-media-card
     (append
      (list :src (or path remote-url "")
            :kind kind
            :alt (or missing-label alt)
            :caption caption
            :max-columns max-cols
            :max-rows max-rows
            :exists exists
            :playable playable
            :playing playing
            :on-open-viewer open-viewer
            :on-open-viewer-at open-viewer-at
            :on-open-external open-external)
      (when size (list :source-size size))
      (when duration (list :duration duration))
      (when handle (list :handle handle))
      (when on-toggle-play (list :on-toggle-play on-toggle-play)))
     nil)))

(defun etaf-org--file-card (block env)
  "Return a card for a file BLOCK in ENV."
  (let ((path (or (plist-get block :path) (plist-get block :target) ""))
        (label (or (plist-get block :label) "文件")))
    (etaf-node 'box
               (list :width 'stretch
                     :border (etaf-org--hairline env)
                     :background-color (etaf-org--color env :panel)
                     :padding '((lh 0) (ch 2)))
               (list (etaf-org--leaf-button
                      env
                      (format "%s：%s" label path)
                      (lambda () (etaf-org--act env :open path))
                      :color (etaf-org--color env :link)
                      :help (format "打开 %s" path))))))

;;; ---------------------------------------------------------------------------
;;; Tables (sorting, highlighting, zebra, TSV copy, TBLFM)
;;; ---------------------------------------------------------------------------

(defun etaf-org--parse-int-list (spec)
  "Parse whitespace/comma-separated positive integers from SPEC."
  (when (stringp spec)
    (cl-loop for tok in (split-string spec "[, \t]+" t)
             when (string-match-p "\\`[0-9]+\\'" tok)
             collect (string-to-number tok))))

(defun etaf-org--parse-cell-coords (spec)
  "Parse `ROW:COL' pairs from SPEC into alist of `(ROW . COL)'."
  (when (stringp spec)
    (cl-loop for tok in (split-string spec "[, \t]+" t)
             when (string-match "\\`\\([0-9]+\\):\\([0-9]+\\)\\'" tok)
             collect (cons (string-to-number (match-string 1 tok))
                           (string-to-number (match-string 2 tok))))))

(defun etaf-org--table-tsv (rows)
  "Serialize parsed table ROWS as tab-separated values."
  (etaf-doc-table-tsv
   (mapcar (lambda (row)
             (mapcar (lambda (cell)
                       (list :text (etaf-org-inline-plain-text
                                    (plist-get cell :inlines))))
                     (plist-get row :cells)))
           rows)))

(defun etaf-org--sort-table-rows (body-rows col dir)
  "Return BODY-ROWS sorted by 0-based COL in DIR (`asc' or `desc')."
  (etaf-doc-table-sort-rows
   body-rows col dir
   (lambda (row c)
     (let ((cell (nth c (plist-get row :cells))))
       (etaf-org-inline-plain-text (plist-get cell :inlines))))))

(defun etaf-org--table-header-fill (env)
  "Return the header tint for a table in ENV, deepened to stay visible."
  (let* ((page (or (plist-get env :background)
                   (etaf-org--color env :bg)))
         (ink (etaf-org--color env :ink))
         (tint (etaf-org--color env :table-header)))
    (if (and page ink tint
             (< (or (etaf-ui-color-contrast tint page) 2.0) 1.12))
        (etaf-ui-color-mix page ink 0.08)
      tint)))

(defun etaf-org--table-cell-has-image-p (inlines)
  "Return non-nil when table cell INLINES hold a readable local image."
  (cl-some (lambda (n)
             (when-let* ((m (plist-get n :media)))
               (and (eq (plist-get m :kind) 'image)
                    (plist-get m :exists))))
           inlines))

(defun etaf-org--table-formula-footer (block env node-env)
  "Return optional `#+TBLFM:' formula footer View for table BLOCK."
  (when-let* ((tblfm (plist-get block :tblfm)))
    (let ((session (plist-get env :session))
          (lno (plist-get block :line-start)))
      (etaf-node
       'flex
       (list :width 'stretch :margin-top '(lh 1)
             :align-items 'center :column-gap '(ch 2))
       (delq nil
             (list
              (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1
                                    :wrap-mode 'word)
                         (list (etaf-node 'text
                                          (list :color (etaf-org--color env :faint)
                                                :font-family (etaf-org--mono)
                                                :translate 'no)
                                          (list (format "公式：%s" tblfm)))))
              (when (and etaf-org-allow-babel session lno)
                (etaf-org--leaf-button
                 node-env " ↻ 重算 "
                 (lambda () (etaf-org-assets-recalc-table session lno))
                 :color (etaf-org--color env :accent)
                 :help "通过 Org 表公式重算此表格"))))))))

(defun etaf-org--table-cell-data (cell align env hi-fg)
  "Build one `etaf-doc-table-view' cell spec for CELL with ALIGN in ENV."
  (let ((inlines (and cell (plist-get cell :inlines))))
    (list :text (if inlines (etaf-org-inline-plain-text inlines) "")
          :align align
          :has-image (and inlines (etaf-org--table-cell-has-image-p inlines))
          :content-fn
          (when inlines
            (lambda (inner-w eff-align highlighted is-header)
              (let ((cell-env (copy-sequence env)))
                (setq cell-env (plist-put cell-env :table-cell t))
                (setq cell-env (plist-put cell-env :table-cell-width inner-w))
                (setq cell-env (plist-put cell-env :table-cell-align eff-align))
                (etaf-org--inline-nodes
                 inlines cell-env
                 (append (when (or is-header highlighted) '(:font-weight bold))
                         (when highlighted (list :color hi-fg))))))))))

(defun etaf-org--table-view (block env &optional opts)
  "Return the 3-line booktabs table View of BLOCK in ENV via `etaf-doc-table-view'."
  (let* ((all-rows (plist-get block :rows))
         (columns (max 1 (or (plist-get block :columns) 1)))
         (header-count (or (plist-get block :header-count) 0))
         (table-align (pcase (plist-get opts :align)
                        ('center 'center)
                        ((or 'right 'end) 'right)
                        ((or 'left 'start) 'left)
                        (_ nil)))
         (aligns (plist-get block :aligns))
         (node-env (or (plist-get opts :env) (etaf-org--make-node-env nil block env)))
         (sortable (plist-get opts :sortable))
         (hi-accent (or (plist-get opts :highlight) 'warning))
         (hi-fg (etaf-org-accent node-env hi-accent))
         (hi-bg (etaf-org-accent node-env hi-accent t))
         (hdr-bg (or (and (plist-get opts :header-background)
                          (etaf-org-surface node-env (plist-get opts :header-background)))
                     (etaf-org--table-header-fill env)))
         (stripe-bg (or (and (plist-get opts :stripe-background)
                             (etaf-org-surface node-env (plist-get opts :stripe-background)))
                        (etaf-org--color env :table-stripe)))
         (border-col (or (etaf-org--color env :border) (etaf-org--muted env)))
         (title (or (plist-get opts :title) (plist-get block :caption)))
         (num-prefix (when (and (eq (plist-get opts :numbering) 'decimal)
                                (plist-get block :derived-number))
                       (format "表 %s：" (plist-get block :derived-number))))
         (full-title (when (or title num-prefix)
                       (concat (or num-prefix "") (or title ""))))
         (data-rows
          (mapcar
           (lambda (row)
             (let ((cells-list (plist-get row :cells)))
               (cl-loop for col-idx below columns
                        collect (etaf-org--table-cell-data
                                 (nth col-idx cells-list)
                                 (or (nth col-idx aligns) table-align 'left)
                                 env hi-fg))))
           all-rows)))
    (etaf-doc-table-view
     (list :palette (plist-get env :palette)
           :hover-p (etaf-org--hover-p node-env)
           :hairline (etaf-org--hairline env)
           :header-rule (list '(px 1) 'solid
                              (or (etaf-org--color env :table-border) border-col))
           :style 'booktabs
           :columns columns
           :rows data-rows
           :header-count header-count
           :rules (plist-get block :rules)
           :widths-cookie (plist-get block :widths)
           :width (or (plist-get env :width) 88)
           :viewport-width (plist-get env :viewport-width)
           :measure-gutter etaf-org--measure-gutter
           :narrowed (plist-get env :narrowed)
           :sortable sortable
           :sort-col (and sortable (etaf-org-block-state node-env :sort-col nil))
           :sort-dir (and sortable (etaf-org-block-state node-env :sort-dir nil))
           :on-sort (lambda (col dir)
                      (etaf-org-set-block-state node-env :sort-col col)
                      (etaf-org-set-block-state node-env :sort-dir dir))
           :title full-title
           :copy (plist-get opts :copy)
           :on-copy (lambda (tsv row-count)
                      (etaf-org--copy-to-kill-ring
                       tsv (format "表格（%d 行）" row-count)))
           :zebra (plist-get opts :zebra)
           :highlight-rows (etaf-doc-table-parse-int-list (plist-get opts :highlight-rows))
           :highlight-columns (etaf-doc-table-parse-int-list (plist-get opts :highlight-columns))
           :highlight-cells (etaf-doc-table-parse-cell-coords (plist-get opts :highlight-cells))
           :highlight-fg hi-fg
           :highlight-bg hi-bg
           :table-align table-align
           :header-bg hdr-bg
           :stripe-bg stripe-bg
           :footer-view (etaf-org--table-formula-footer block env node-env)))))

;;; ---------------------------------------------------------------------------
;;; Lists (with surgical checkbox toggling)
;;; ---------------------------------------------------------------------------

(defun etaf-org--list-marker-text (item)
  "Return the text that marks ITEM in an ordered list, or nil."
  (when (plist-get item :ordered)
    (let* ((marker (plist-get item :marker))
           (suffix (if (and marker (eq (aref marker (1- (length marker))) ?\)))
                       ")" "."))
           (counter (plist-get item :counter)))
      (cond (counter (concat counter suffix))
            (marker marker)
            (t (format "%d." (or (plist-get item :number) 1)))))))

(defun etaf-org--list-marks (items)
  "Return the marker column width shared by ITEMS."
  (let ((width 1))
    (dolist (item items)
      (cond
       ((plist-get item :checkbox) (setq width (max width 1)))
       ((plist-get item :term) nil)
       (t (when-let* ((text (etaf-org--list-marker-text item)))
            (setq width (max width (string-width text)))))))
    width))

(defun etaf-org--list-marker (item env marks)
  "Return the marker View of list ITEM in ENV in a MARKS wide column.
Checkboxes use font-native geometric squares (`■', `◧', `□') matching
`etaf-doc-markdown', so line height never shifts across CJK/Latin fonts."
  (let ((cb (plist-get item :checkbox))
        (lno (plist-get item :line-start))
        (session (plist-get env :session)))
    (cond
     (cb
      (let* ((glyph (pcase cb ('on "■") ('partial "◧") (_ "□")))
             (col (pcase cb
                    ('on (etaf-org--color env :accent))
                    ('partial (etaf-org--color env :warn))
                    (_ (etaf-org--color env :muted))))
             (interactive-p (and etaf-org-interactive-checkbox session lno))
             (hover (and interactive-p (etaf-org--hover-fill env 'soft))))
        (etaf-node
         'text
         (append
          (list :color col)
          (when interactive-p
            (list :role 'checkbox :tab-index 0 :pointer 'hand
                  :aria-checked (if (eq cb 'on) t 'false)
                  :help-echo (if (eq cb 'on) "标记为未完成" "标记为已完成")
                  :on-press (lambda () (etaf-org-assets-toggle-checkbox session lno))))
          (when hover (list :hover-style (list :background-color hover))))
         (list glyph))))
     ((plist-get item :ordered)
      (etaf-node 'text
                 (list :color (etaf-org--color env :muted)
                       :font-family (etaf-org--mono))
                 (list (format (format "%%%ds" marks)
                               (etaf-org--list-marker-text item)))))
     (t (etaf-node 'text
                   (list :color (etaf-org--color env :muted))
                   (list "•"))))))

(defun etaf-org--list-view (block env)
  "Return the list View of BLOCK in ENV."
  (let* ((items (plist-get block :items))
         (marks (etaf-org--list-marks items))
         (description (cl-some (lambda (item) (plist-get item :term)) items))
         (views nil))
    (dolist (item items)
      (let* ((term (plist-get item :term))
             (cb (plist-get item :checkbox))
             (content (etaf-org--render-blocks (plist-get item :blocks) env))
             (multi (> (length content) 1)))
        (push
         (if term
             (etaf-node 'column
                        (list :width 'stretch :item-gap '(lh 0))
                        (list
                         (if cb
                             (etaf-node 'flex (list :width 'stretch :align-items 'start
                                                    :column-gap '(ch 1))
                                        (list (etaf-org--list-marker item env 1)
                                              (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1
                                                                    :wrap-mode 'word)
                                                         (etaf-org--inline-nodes
                                                          term env '(:font-weight bold)))))
                           (etaf-node 'box
                                      (list :width 'stretch :wrap-mode 'word)
                                      (etaf-org--inline-nodes
                                       term env '(:font-weight bold))))
                         (etaf-node 'column
                                    (list :width 'stretch
                                          :item-gap (list 'lh (if multi 1 0))
                                          :border-left (list '(px 2) 'solid
                                                             (etaf-org--color env :border))
                                          :padding-left '(ch 2))
                                    content)))
           (etaf-node 'flex
                      (list :width 'stretch :align-items 'start)
                      (list
                       (etaf-node 'box
                                  (list :width (list 'ch (1+ marks))
                                        :flex-shrink 0)
                                  (list (etaf-org--list-marker item env marks)))
                       (etaf-node 'column
                                  (list :width 'stretch :min-width '(ch 0)
                                        :item-gap (list 'lh (if multi 1 0)))
                                  content))))
         views)))
    (etaf-node 'column
               (list :width 'stretch
                     :item-gap (list 'lh (if description 1 0)))
               (nreverse views))))

;;; ---------------------------------------------------------------------------
;;; Code blocks (syntax highlight, markers, folding, copy, Babel, RESULTS)
;;; ---------------------------------------------------------------------------

(defun etaf-org--drawer-view (drawer env hidden &optional opts)
  "Return the View of DRAWER in ENV with local click toggle or global HIDDEN."
  (let* ((name (or (plist-get drawer :name) "DRAWER"))
         (text (or (plist-get drawer :text) ""))
         (blocks (plist-get drawer :blocks))
         (doc-opts (plist-get (plist-get env :document) :options))
         (opt-drawers (plist-get doc-opts :drawers))
         (opt-open (or (eq opt-drawers t)
                       (and (listp opt-drawers) (member name opt-drawers))))
         (node-env (or (plist-get opts :env) (etaf-org--make-node-env nil drawer env)))
         (local-open (etaf-org-block-state node-env :drawer-open nil))
         (open (or hidden opt-open local-open))
         (surface (when (plist-get opts :surface)
                    (etaf-org-surface node-env (plist-get opts :surface)))))
    (if open
        (etaf-node 'column
                   (append
                    (list :width 'stretch :item-gap '(lh 1)
                          :border-left (list '(px 2) 'solid (etaf-org--color env :border))
                          :padding '((lh 0) (ch 2)))
                    (when surface (list :background-color surface)))
                   (delq nil
                         (append
                          (list
                           (etaf-org--leaf-button
                            node-env (format "▾ 抽屉 %s" name)
                            (lambda ()
                              (if hidden
                                  (etaf-org--act env :hidden)
                                (etaf-org-set-block-state node-env :drawer-open nil)))
                            :color (etaf-org--color env :muted)
                            :help "折叠抽屉"))
                          (if blocks
                              (etaf-org--render-blocks blocks env)
                            (unless (string-empty-p text)
                              (list (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                               (list (etaf-node 'text
                                                                (list :color (etaf-org--color env :ink))
                                                                (list text))))))))))
      (etaf-node 'box (list :padding-left '(ch 0) :translate 'no)
                 (list (etaf-org--leaf-button
                        node-env (format "▸ 抽屉 %s" name)
                        (lambda () (etaf-org-set-block-state node-env :drawer-open t))
                        :color (etaf-org--color env :muted)
                        :hover-variant 'soft
                        :help "展开抽屉内容"))))))

(defun etaf-org--quote-view (block env &optional opts)
  "Return the quote View of BLOCK in ENV with optional style OPTS."
  (let* ((node-env (etaf-org--make-node-env nil block env))
         (bg (or (and (plist-get opts :background)
                      (etaf-org-surface node-env (plist-get opts :background)))
                 (etaf-org--color env :quote-bg)))
         (blw (etaf-doc-ctx-border-width (plist-get opts :border-left-width) 3))
         (mtop (plist-get opts :margin-top))
         (mbot (plist-get opts :margin-bottom))
         (fstyle (plist-get opts :font-style))
         (attr-inlines (plist-get block :attribution-inlines))
         (attr-raw (plist-get block :attribution)))
    (etaf-node 'box
               (append
                (list :width 'stretch
                      :border-left (list blw 'solid (etaf-org--color env :quote-bar))
                      :color (etaf-org--color env :muted)
                      :padding '((lh 0) (ch 2)))
                (when bg (list :background-color bg))
                (when (and (consp mtop) (> (or (cadr mtop) 0) 0))
                  (list :margin-top mtop))
                (when (and (consp mbot) (> (or (cadr mbot) 0) 0))
                  (list :margin-bottom mbot))
                (when (eq fstyle 'italic) (list :font-style 'italic)))
               (delq nil
                     (list
                      (etaf-node 'column
                                 (list :width 'stretch :item-gap '(lh 1))
                                 (etaf-org--render-blocks (plist-get block :blocks) env))
                      (when (or attr-inlines attr-raw)
                        (etaf-node 'box
                                   (list :width 'stretch :text-align 'right)
                                   (cons (etaf-node 'text
                                                    (list :color (etaf-org--color env :muted))
                                                    (list "— "))
                                         (if attr-inlines
                                             (etaf-org--inline-nodes
                                              attr-inlines env
                                              (list :color (etaf-org--color env :muted)))
                                           (list (etaf-node 'text
                                                            (list :color (etaf-org--color env :muted))
                                                            (list attr-raw))))))))))))

(defun etaf-org--verse-view (block env)
  "Return the verse View of BLOCK preserving indentation and inline markup."
  (let ((lines (plist-get block :lines)))
    (if lines
        (etaf-node 'column
                   (list :width 'stretch :item-gap '(lh 0)
                         :border-left (list '(px 2) 'solid (etaf-org--color env :border))
                         :padding-left '(ch 2))
                   (mapcar
                    (lambda (ln)
                      (let ((indent (or (plist-get ln :indent) 0))
                            (inlines (plist-get ln :inlines)))
                        (etaf-node 'box
                                   (list :width 'stretch :wrap-mode 'word
                                         :padding-left (list 'ch indent))
                                   (if inlines
                                       (etaf-org--inline-nodes inlines env)
                                     (list (etaf-node 'text nil (list " ")))))))
                    lines))
      (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                 (list (etaf-node 'text (list :color (etaf-org--color env :ink))
                                  (list (or (plist-get block :text) ""))))))))

(defun etaf-org--math-view (block env &optional opts)
  "Return the display math / LaTeX environment View of BLOCK in ENV."
  (let* ((type (plist-get block :type))
         (num-opt (if (plist-member opts :numbering) (plist-get opts :numbering) 'decimal))
         (eq-num (unless (eq num-opt 'none) (plist-get block :derived-number)))
         (align (pcase (plist-get opts :align)
                  ((or 'left 'start) 'start)
                  ((or 'right 'end) 'end)
                  (_ 'center))))
    (or (when-let* ((picture (plist-get block :picture)))
          (etaf-org--typeset-figure
           'math picture env eq-num nil (plist-get block :picture-pixels)))
        (let ((body (etaf-node 'text
                               (list :color (etaf-org--color env :ink)
                                     :font-family (etaf-org--mono)
                                     :font-style 'italic)
                               (list (or (plist-get block :text) "")))))
          (etaf-node 'flex
                     (list :width 'stretch :translate 'no
                           :background-color (etaf-org--color env :panel)
                           :border-left (when (eq type 'latex-environment)
                                          (list '(px 2) 'solid (etaf-org--color env :border)))
                           :padding '((lh 1) (ch 2))
                           :justify-content (if eq-num 'space-between align)
                           :align-items 'center)
                     (if eq-num
                         (list (etaf-node 'box (list :width '(ch 4)) nil)
                               body
                               (etaf-node 'text (list :color (etaf-org--color env :muted))
                                          (list eq-num)))
                       (list body)))))))

(provide 'etaf-org-views-blocks)
;;; etaf-org-views-blocks.el ends here
