;;; etaf-md-nodes.el --- Shipped node definitions for etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Installs the shared 50-schema container and living-document catalog onto
;; `etaf-md--registry' via `etaf-doc-install-standard-catalog', and registers
;; the Markdown-specific schemas (`table', `npm-badge', `npm-to' and the 6 AST
;; block stubs).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md-node)
(require 'etaf-md-session)
(require 'etaf-md-media)
(require 'etaf-md-qrcode)
(require 'etaf-md-assets)
(require 'etaf-md-env)

;;; ---------------------------------------------------------------------------
;;; Markdown dialect adapters for `etaf-doc-install-standard-catalog'
;;; ---------------------------------------------------------------------------

(defun etaf-md--catalog-list-items (env _ctx)
  "Return plain-text strings of top-level list items inside ENV."
  (let ((items nil))
    (dolist (child (etaf-md-children env))
      (when (eq (etaf-md-node-type child) 'list)
        (dolist (li (etaf-md-children env child))
          (when (eq (etaf-md-node-type li) 'list-item)
            (push (or (etaf-md-attr env :text li) "") items)))))
    (nreverse items)))

(defun etaf-md--catalog-block-children (env _ctx want-type)
  "Return block children of ENV for WANT-TYPE (excluding `list' inside `steps')."
  (let ((kids (etaf-md-children env)))
    (if (and (eq want-type 'step)
             (= 1 (length kids))
             (eq (etaf-md-node-type (car kids)) 'list))
        nil
      kids)))

(defun etaf-md--tree-item-strong-p (item)
  "Return non-nil when list-item node ITEM starts with a Markdown `strong' run."
  (let* ((block (etaf-md-node-block item))
         (children (and (listp block) (plist-get block :children)))
         (first-para (car children))
         (inlines (and (listp first-para) (plist-get first-para :children))))
    (and inlines (eq (plist-get (car inlines) :type) 'strong))))

(defun etaf-md--tree-forest (env items)
  "Convert list-item nodes ITEMS into `etaf-doc-node-file-tree-view' forest."
  (mapcar (lambda (item)
            (list :text (or (etaf-md-attr env :text item) "")
                  :strong (etaf-md--tree-item-strong-p item)
                  :children (etaf-md--tree-forest
                             env (seq-filter
                                  (lambda (n) (eq (etaf-md-node-type n) 'list-item))
                                  (etaf-md-children env item)))))
          (seq-filter (lambda (n) (eq (etaf-md-node-type n) 'list-item)) items)))

(defun etaf-md--catalog-file-tree (env _ctx)
  "Extract `file-tree' forest from ENV's first list child."
  (when-let* ((list-node (car (etaf-md-children env))))
    (etaf-md--tree-forest env (etaf-md-children env list-node))))

(defun etaf-md--chat-marker (node)
  "Return `(KIND . TEXT)' when NODE is a chat marker paragraph."
  (when (eq (etaf-md-node-type node) 'paragraph)
    (let ((text (string-trim (etaf-md--inline-text (etaf-md-node-block node)))))
      (cond
       ((string-match "\\`{:\\(.+\\)}\\'" text) (cons 'date (match-string 1 text)))
       ((string-match "\\`{\\(.+\\)}\\'" text) (cons 'sender (match-string 1 text)))))))

(defun etaf-md--chat-items (env _ctx)
  "Convert ENV's children into `etaf-doc-node-chat-view' items."
  (let ((items nil) (current nil))
    (cl-flet ((finish ()
                (when current
                  (push (list :kind 'message
                              :name (nth 0 current)
                              :self (nth 1 current)
                              :view (etaf-md-render env (nreverse (nth 2 current))))
                        items)
                  (setq current nil))))
      (dolist (child (etaf-md-children env))
        (let ((marker (etaf-md--chat-marker child)))
          (pcase (car-safe marker)
            ('date (finish) (push (list :kind 'date :text (cdr marker)) items))
            ('sender
             (finish)
             (let ((name (cdr marker)))
               (setq current (list (unless (equal name ".") name)
                                   (equal name ".") nil))))
            (_ (when current
                 (setcar (nthcdr 2 current) (cons child (nth 2 current))))))))
      (finish))
    (nreverse items)))

(defun etaf-md--tab-label (env _ctx tab _idx _count _code-p)
  "Return TAB's label: its title, or its first fenced code block language."
  (or (etaf-md-attr env :title tab)
      (when-let* ((code (seq-find (lambda (c) (eq (etaf-md-node-type c) 'code-block))
                                  (etaf-md-children env tab))))
        (etaf-md-attr env :language code))
      ""))

(defun etaf-md--code-tab-page (env _inner-ctx page)
  "Paint `code-tabs' PAGE flush without a second border or language header."
  (etaf-node
   'column (list :width 'stretch :item-gap '(lh 0))
   (mapcar
    (lambda (child)
      (if (eq (etaf-md-node-type child) 'code-block)
          (etaf-doc-markdown-view-block
           (plist-put (plist-put (copy-sequence (etaf-md-node-block child))
                                 :header nil)
                      :frame nil)
           (etaf-md--markdown-env env))
        (etaf-md--paint child env)))
    (etaf-md-children env page))))

(defun etaf-md--swiper-slide-picture (env slide)
  "Return SLIDE's single static image URL when SLIDE holds only that picture."
  (let ((children (etaf-md-children env slide)))
    (when (= 1 (length children))
      (let ((block (etaf-md-node-block (car children))))
        (when (eq (plist-get block :type) 'paragraph)
          (let ((images (seq-filter (lambda (n) (eq (plist-get n :type) 'image))
                                    (plist-get block :children))))
            (when (= 1 (length images))
              (let ((url (plist-get (car images) :url)))
                (when (and (stringp url)
                           (memq (etaf-md--media-kind url) '(image animation)))
                  url)))))))))

(defun etaf-md--catalog-swiper-slide (env _inner-ctx slide)
  "Render one `swiper' SLIDE inside ENV."
  (let* ((inner-env (etaf-md--env-narrow-lazy
                     env (lambda (avail) (max 8 (- avail 6)))))
         (pic (etaf-md--swiper-slide-picture env slide)))
    (if pic
        (etaf-node 'column (list :width 'stretch :cross-align 'center)
                   (list (etaf-md--media-picture
                          pic (etaf-md--component-view-env inner-env)
                          (max 8 (- (etaf-md-available-width inner-env) 2))
                          14)))
      (etaf-md--child-view inner-env slide))))

(defun etaf-md--catalog-code-tree-files (env _ctx)
  "Build `code-tree' file descriptors from ENV's `@file' children."
  (mapcar
   (lambda (file)
     (let* ((code-node (car (etaf-md-children env file)))
            (blk (and code-node (etaf-md-node-block code-node))))
       (list :path (or (etaf-md-attr env :title file) "")
             :lang (and blk (plist-get blk :lang))
             :code-view-fn
             (lambda (_pane-w)
               (when blk
                 (etaf-doc-markdown-view-block
                  (plist-put (plist-put (copy-sequence blk) :frame nil)
                             :header nil)
                  (etaf-md--component-view-env env)))))))
   (etaf-md-children env)))

(defun etaf-md--catalog-image-card-opts (env _ctx)
  "Build `etaf-doc-node-image-card-view' options for Markdown ENV."
  (let* ((src (etaf-md-attr env :src))
         (href (etaf-md-attr env :href))
         (ve (let ((v (etaf-md--component-view-env env)))
               (if href (plist-put (copy-sequence v) :no-lightbox t) v)))
         (max-cols (min (or (etaf-md-attr env :width) 46)
                        (max 20 (- (etaf-md-available-width env) 4))))
         (grid (etaf-md--media-picture-size src ve max-cols 14))
         (cols (if grid (car grid) max-cols)))
    (list :hug-image-p t
          :columns cols
          :image-view (etaf-md--media-picture src ve cols 14))))

(defun etaf-md--catalog-qrcode-opts (env _ctx)
  "Build `etaf-doc-node-qrcode-view' options for Markdown ENV."
  (let* ((node (etaf-md-env-node env))
         (path (and node (plist-get (etaf-md-node-block node) :qr)))
         (ready (and path (file-exists-p path))))
    (list :image-view (when ready
                        (etaf-md--media-picture
                         path (etaf-md--component-view-env env) 24 24))
          :available-p (etaf-md-qrcode-available-p))))

(defun etaf-md--catalog-first-code (env &optional node)
  "Return the first `code-block' plist inside NODE (or ENV), or nil."
  (let* ((kids (etaf-md-children env node))
         (code (seq-find (lambda (c) (eq (etaf-md-node-type c) 'code-block)) kids)))
    (and code (etaf-md-node-block code))))

(defun etaf-md--catalog-diff-lines (env child)
  "Extract raw text lines from `diff' slot CHILD in ENV."
  (let ((code (etaf-md--catalog-first-code env child)))
    (if code
        (split-string (string-trim-right (or (plist-get code :text) "") "\n") "\n")
      (let* ((block (etaf-md-node-block child))
             (kids (and (listp block) (plist-get block :children))))
        (split-string
         (string-trim-right
          (mapconcat (lambda (b) (or (plist-get b :text) "")) kids "\n") "\n")
         "\n")))))

(defun etaf-md--diff-view (env)
  "Render `diff' widget View for `etaf-md-node' children in ENV."
  (let* ((kids (etaf-md-children env))
         (old-n (seq-find (lambda (c) (eq (etaf-md-node-type c) 'before)) kids))
         (new-n (seq-find (lambda (c) (eq (etaf-md-node-type c) 'after)) kids)))
    (if (not (and old-n new-n))
        (etaf-doc-widget-notice (etaf-md-env-palette env)
                                "diff 需要 @before 与 @after 两个子块" 'danger)
      (etaf-doc-widget-diff-view
       (etaf-md--doc-ctx env)
       (list :title (etaf-md-attr env :title)
             :old-title (or (etaf-md-attr env :title old-n) "旧实现")
             :new-title (or (etaf-md-attr env :title new-n) "新实现")
             :old-lines (etaf-md--catalog-diff-lines env old-n)
             :new-lines (etaf-md--catalog-diff-lines env new-n))))))

(defun etaf-md--pros-cons-view (env)
  "Render `pros-cons' widget View for `etaf-md-node' children in ENV."
  (let* ((kids (etaf-md-children env))
         (pro (seq-find (lambda (c) (eq (etaf-md-node-type c) 'pro)) kids))
         (con (seq-find (lambda (c) (eq (etaf-md-node-type c) 'con)) kids)))
    (etaf-doc-widget-pros-cons-view
     (etaf-md--doc-ctx env)
     (list :title (etaf-md-attr env :title)
           :has-pro t :has-con t
           :pro-title (or (and pro (etaf-md-attr env :title pro)) "优势")
           :con-title (or (and con (etaf-md-attr env :title con)) "局限")
           :pro-body-fn
           (lambda (w)
             (when pro (etaf-md--child-view (etaf-md--env-with-width env w) pro)))
           :con-body-fn
           (lambda (w)
             (when con (etaf-md--child-view (etaf-md--env-with-width env w) con)))))))

;;; ---------------------------------------------------------------------------
;;; Install standard 50-schema shared catalog
;;; ---------------------------------------------------------------------------

(etaf-doc-install-standard-catalog
 etaf-md--registry
 :dialect 'markdown
 :ctx-fn #'etaf-md--doc-ctx
 :list-items-fn #'etaf-md--catalog-list-items
 :block-children-fn #'etaf-md--catalog-block-children
 :file-tree-fn #'etaf-md--catalog-file-tree
 :open-rel-file-fn
 (lambda (env _ctx rel-path)
   (let ((session (etaf-md-env-session env)))
     (if-let* ((abs (etaf-md-assets--safe-path session rel-path)))
         (etaf-md-assets-jump-file session abs)
       (message "找不到文件：%s" rel-path))))
 :chat-items-fn #'etaf-md--chat-items
 :tab-label-fn #'etaf-md--tab-label
 :code-tab-body-fn #'etaf-md--code-tab-page
 :swiper-slide-fn #'etaf-md--catalog-swiper-slide
 :code-tree-files-fn #'etaf-md--catalog-code-tree-files
 :image-card-fn #'etaf-md--catalog-image-card-opts
 :qrcode-fn #'etaf-md--catalog-qrcode-opts
 :demo-source-fn
 (lambda (env _ctx)
   (let* ((src (or (etaf-md-node-source (etaf-md-env-node env)) ""))
          (raw (string-trim
                (replace-regexp-in-string
                 "\\`[ \t]*:::[^\n]*\n\\|\n[ \t]*:::[ \t]*\\'" "" src))))
     (cons raw "markdown")))
 :asset-data
 (lambda (env _ctx _kind)
   (let* ((node (etaf-md-env-node env))
          (block (and node (etaf-md-node-block node))))
     (and (listp block) (plist-get block :asset-data))))
 :run-spec-fn
 (lambda (env _ctx)
   (let ((code (etaf-md--catalog-first-code env)))
     (list :cmd (and code (plist-get code :text))
           :lang (or (and code (plist-get code :lang)) "sh")
           :result (etaf-md-block-state env :run-result nil)))))

(etaf-doc-registry-set-view etaf-md--registry 'diff #'etaf-md--diff-view :replace t)
(etaf-doc-registry-set-view etaf-md--registry 'pros-cons #'etaf-md--pros-cons-view :replace t)
(etaf-md--sync-definitions)

;;; ---------------------------------------------------------------------------
;;; Markdown-specific container schemas (`table', `npm-badge', `npm-to')
;;; ---------------------------------------------------------------------------

(defun etaf-md--table-cell-has-image-p (cell)
  "Return non-nil when table CELL contains an image or inline `<img>' node."
  (let ((block (and cell (etaf-md-node-block cell))))
    (cl-labels ((walk (nodes)
                  (cl-some (lambda (n)
                             (or (eq (plist-get n :type) 'image)
                                 (and (eq (plist-get n :type) 'html)
                                      (string-match-p "<img\\b[^>]*\\bsrc="
                                                      (or (plist-get n :text) "")))
                                 (walk (plist-get n :children))))
                           nodes)))
      (and block (walk (plist-get block :children))))))

(defun etaf-md--table-cell-content (cell md-env env inner-width align)
  "Return rendered inline view list for table CELL under MD-ENV and ENV."
  (let* ((block (etaf-md-node-block cell))
         (inlines (and block (plist-get block :children))))
    (if (null inlines)
        (list (etaf-node 'text nil (list (or (etaf-md-attr env :text cell) ""))))
      (let* ((cell-env (let ((copy (copy-sequence md-env))
                             (w (max 4 (or inner-width (plist-get md-env :width) 24))))
                         (setq copy (plist-put copy :table-cell t))
                         (setq copy (plist-put copy :width w))
                         (setq copy (plist-put copy :table-cell-width w))
                         (setq copy (plist-put copy :table-cell-align (or align 'left)))
                         copy))
             (rendered (etaf-doc-markdown-view-block block cell-env)))
        (if rendered (list rendered)
          (list (etaf-node 'text nil (list (or (etaf-md-attr env :text cell) "")))))))))

(defun etaf-md--table-view (env rows)
  "Paint ROWS of the `:::table' container via `etaf-doc-table-view'."
  (let* ((first-row (car rows))
         (columns (length (etaf-md-children env first-row)))
         (md-env (etaf-md--markdown-env env))
         (sort-state (and (etaf-md-attr env :sortable)
                          (etaf-md-block-state env :sort nil)))
         (border-col (or (etaf-md--palette-value (etaf-md-env-palette env) :border)
                         (etaf-md--muted env)))
         (data-rows
          (mapcar
           (lambda (row)
             (mapcar
              (lambda (cell)
                (let ((c cell))
                  (list :text (or (etaf-md-attr env :text c) "")
                        :align (etaf-md-attr env :align c)
                        :has-image (etaf-md--table-cell-has-image-p c)
                        :content-fn (lambda (inner-w align _hi _hdr)
                                      (etaf-md--table-cell-content
                                       c md-env env inner-w align)))))
              (etaf-md-children env row)))
           rows)))
    (etaf-doc-table-view
     (list :palette (etaf-md-env-palette env)
           :hover-p (etaf-md--hover-p env)
           :hairline (etaf-md--hairline env)
           :header-rule (list '(px 1) 'solid border-col)
           :style 'grid
           :columns columns
           :rows data-rows
           :header-count 1
           :width (etaf-md-available-width env)
           :sortable (etaf-md-attr env :sortable)
           :sort-col (car-safe sort-state)
           :sort-dir (cdr-safe sort-state)
           :on-sort (lambda (col dir)
                      (etaf-md-set-block-state env :sort (when dir (cons col dir))))
           :title (etaf-md-attr env :title)
           :copy (etaf-md-attr env :copy)
           :highlight-rows (etaf-doc-table-parse-int-list
                            (etaf-md-attr env :highlight-rows))
           :highlight-columns (etaf-doc-table-parse-int-list
                               (etaf-md-attr env :highlight-columns))
           :highlight-cells (etaf-doc-table-parse-cell-coords
                             (etaf-md-attr env :highlight-cells))
           :highlight-fg (etaf-md-accent env (etaf-md-attr env :highlight))
           :table-align (etaf-md-attr env :align)
           :text-align (etaf-md-attr env :text-align)
           :header-bg (etaf-md-surface env (etaf-md-attr env :header-background))
           :stripe-bg (etaf-md-surface env (etaf-md-attr env :stripe-background))
           :background (etaf-md-surface env (etaf-md-attr env :background))
           :margin-top (etaf-doc-ctx-vertical-length (etaf-md-attr env :margin-top))
           :margin-bottom (etaf-doc-ctx-vertical-length
                           (etaf-md-attr env :margin-bottom))))))

(etaf-md--define-shipped 'table
  :name "table"
  :summary "带标题、排序与行列高亮的表格"
  :attrs '((title             :type string  :doc "表格上方一行标题")
           (highlight-rows    :type string  :doc "高亮的行号，空格分隔")
           (highlight-columns :type string  :doc "高亮的列号，空格分隔")
           (highlight-cells   :type string  :doc "高亮的单元格，写成 行:列，空格分隔")
           (align             :type enum :one-of (left center right)
                              :doc "整张表的对齐，盖过 text-align")
           (copy              :type boolean :default nil :doc "在标题下画一个复制整表的一行")
           (sortable          :type boolean :default nil :doc "允许点击表头按列排序")
           (highlight         :type accent  :default warning :doc "高亮用哪个强调值")
           (background        :type surface :default page :doc "表格底色")
           (color             :type color   :default "foreground" :doc "表格文字色")
           (header-background :type surface :default table-header :doc "表头底")
           (stripe-background :type surface :default table-stripe :doc "条纹底")
           (text-align        :type align   :default start :doc "单元格文字位置")
           (margin-top        :type length  :default "0ch" :doc "与上一块的距离")
           (margin-bottom     :type length  :default "0ch" :doc "与下一块的距离"))
  :accepts '((table-block :attrs nil))
  :view (lambda (env)
          (let* ((table-node (car (etaf-md-children env)))
                 (rows (and table-node (etaf-md-children env table-node))))
            (if (null rows)
                (etaf-md--child-view env table-node)
              (etaf-md--table-view env rows)))))

(etaf-md--define-shipped 'npm-badge
  :name "npm-badge"
  :summary "一行静态 npm 徽章：名称、版本与下载量"
  :attrs '((name      :type string :required t :doc "包名")
           (version   :type string :doc "版本号，省略就不画")
           (downloads :type string :doc "下载量文字，省略就不画"))
  :view
  (lambda (env)
    (let ((name (etaf-md-attr env :name))
          (version (etaf-md-attr env :version))
          (downloads (etaf-md-attr env :downloads)))
      (etaf-node
       'row (list :item-gap '(ch 1) :width 'max-content)
       (delq nil
             (list (etaf-node 'etaf-ui-badge (list :text "npm" :variant 'info) nil)
                   (etaf-node 'etaf-ui-badge (list :text name :variant 'neutral) nil)
                   (when version
                     (etaf-node 'etaf-ui-badge
                                (list :text (format "v%s" version) :variant 'success)
                                nil))
                   (when downloads
                     (etaf-node 'etaf-ui-badge
                                (list :text (format "↓ %s" downloads) :variant 'neutral)
                                nil))))))))

(defconst etaf-md--npm-to-managers
  '((npm . "npm") (pnpm . "pnpm") (yarn . "yarn") (bun . "bun") (deno . "deno"))
  "Package managers `npm-to' can write, in their default order.")

(defun etaf-md--npm-to-rewrite (command manager)
  "Return an npm COMMAND rewritten for MANAGER."
  (save-match-data
    (cond
     ((string-match-p "\\`npm +install *\\'" command)
      (pcase manager ('yarn "yarn") ('pnpm "pnpm install")
             ('bun "bun install") ('deno "deno install") (_ "npm install")))
     ((string-match "\\`npm +\\(?:install\\|i\\|add\\) +\\(.+\\)\\'" command)
      (let ((a (match-string 1 command)))
        (pcase manager ('yarn (format "yarn add %s" a))
               ('pnpm (format "pnpm add %s" a))
               ('bun (format "bun add %s" a))
               ('deno (format "deno add %s" a)) (_ command))))
     ((string-match "\\`npm +\\(?:run-script\\|run\\) +\\(.+\\)\\'" command)
      (let ((s (match-string 1 command)))
        (pcase manager ('yarn (format "yarn %s" s))
               ('pnpm (format "pnpm %s" s))
               ('bun (format "bun run %s" s))
               ('deno (format "deno task %s" s)) (_ command))))
     ((string-match "\\`npm +\\(?:uninstall\\|remove\\|rm\\|un\\|unlink\\|r\\) +\\(.+\\)\\'" command)
      (let ((a (match-string 1 command)))
        (pcase manager ('yarn (format "yarn remove %s" a))
               ('pnpm (format "pnpm remove %s" a))
               ('bun (format "bun remove %s" a))
               ('deno (format "deno remove %s" a)) (_ command))))
     ((string-match "\\`npm +create +\\(.+\\)\\'" command)
      (let ((a (match-string 1 command)))
        (pcase manager ('yarn (format "yarn create %s" a))
               ('pnpm (format "pnpm create %s" a))
               ('bun (format "bun create %s" a))
               ('deno (format "deno create %s" a)) (_ command))))
     ((string-match-p "\\`npm +init *\\'" command)
      (pcase manager ('yarn "yarn init") ('pnpm "pnpm init")
             ('bun "bun init") ('deno "deno init") (_ "npm init")))
     ((string-match-p "\\`npm +ci *\\'" command)
      (pcase manager ('yarn "yarn install --immutable")
             ('pnpm "pnpm install --frozen-lockfile")
             ('bun "bun install --frozen-lockfile")
             ('deno "deno install --frozen") (_ command)))
     ((string-match "\\`npx +\\(.+\\)\\'" command)
      (let ((a (match-string 1 command)))
        (pcase manager ('yarn (format "yarn dlx %s" a))
               ('pnpm (format "pnpm dlx %s" a))
               ('bun (format "bunx %s" a))
               ('deno (format "deno run %s" a)) (_ command))))
     (t command))))

(defun etaf-md--npm-to-script (text manager)
  "Return shell TEXT rewritten for MANAGER, command by command."
  (mapconcat
   (lambda (line)
     (mapconcat (lambda (part) (etaf-md--npm-to-rewrite part manager))
                (split-string line "&&" nil " ") " && "))
   (split-string text "\n") "\n"))

(etaf-md--define-shipped 'npm-to
  :name "npm-to"
  :summary "写一条 npm 命令，换成各包管理器的写法"
  :attrs '((tabs :type string :doc "要显示的包管理器，逗号分隔"))
  :view
  (lambda (env)
    (let* ((children (etaf-md-children env))
           (block (and children (etaf-md-node-block (car children))))
           (source (string-trim (or (plist-get block :text) "")))
           (requested (or (etaf-md-attr env :tabs) "npm,pnpm,yarn,bun,deno"))
           (managers (or (seq-filter
                          (lambda (n) (assoc n etaf-md--npm-to-managers))
                          (mapcar #'intern (split-string requested "," t "[ \t]+")))
                         (mapcar #'car etaf-md--npm-to-managers)))
           (active (min (or (etaf-md-block-state env :active 0) 0)
                        (max 0 (1- (length managers)))))
           (manager (nth active managers))
           (synthetic (list :type 'code-block
                            :lang (or (plist-get block :lang) "sh")
                            :header nil :frame nil
                            :text (etaf-md--npm-to-script source manager))))
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0)
                     :border (etaf-md--hairline env)
                     :background-color (etaf-md-surface env 'raised))
       (list
        (etaf-node 'etaf-ui-tabs
                   (list :items (seq-map-indexed
                                 (lambda (name idx)
                                   (list :key idx
                                         :label (cdr (assoc name etaf-md--npm-to-managers))))
                                 managers)
                         :active active :framed nil
                         :on-change (lambda (key)
                                      (etaf-md-set-block-state env :active key)))
                   nil)
        (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 0))
                              :border-top (etaf-md--hairline env))
                   (list (etaf-doc-markdown-view-block
                          synthetic (etaf-md--markdown-env env)))))))))

;;; ---------------------------------------------------------------------------
;;; Text block schema stubs
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'list :summary "列表；子节点是它的每一项")
(etaf-md--define-shipped 'list-item
  :summary "列表的一项，容器可读它的行文字与层级"
  :derived '((text  :type string :doc "这一项的纯文本")
             (depth :type number :integer t :doc "从零开始的嵌套层数")))
(etaf-md--define-shipped 'table-block :summary "表格块；子节点是它的每一行")
(etaf-md--define-shipped 'table-row
  :summary "表格的一行；子节点是它的单元格"
  :derived '((header :type boolean :doc "是不是表头行")))
(etaf-md--define-shipped 'cell
  :summary "表格的一个单元格，容器可读它的文字与对齐"
  :derived '((text  :type string :doc "单元格的纯文本")
             (align :type align  :doc "这一列的对齐")))
(etaf-md--define-shipped 'code-block
  :summary "围栏代码；语言名供代码标签页取用"
  :derived '((language :type string :doc "围栏的语言名")))

(etaf-md-load-node-directory)

(provide 'etaf-md-nodes)
;;; etaf-md-nodes.el ends here
