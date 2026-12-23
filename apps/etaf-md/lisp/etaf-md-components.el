;;; etaf-md-components.el --- Site component catalog for etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Registers the site-showcase containers (`home-box', `image-card',
;; `link-card', `npm-badge', `qrcode', `swiper', `code-tree', `npm-to').
;; Shared views delegate to `etaf-doc-nodes-interactive'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md-node)
(require 'etaf-md-env)

(declare-function etaf-md--child-view "etaf-md-nodes" (env child))
(declare-function etaf-md--media-picture "etaf-md-views" (url env width height &optional alt))
(declare-function etaf-md--media-picture-size "etaf-md-views" (url env width height))
(declare-function etaf-md--media-kind "etaf-md-views" (path &optional declared-kind))
(declare-function etaf-md-qrcode-view "etaf-md-qrcode" (env))
(declare-function etaf-md-qrcode-cached-p "etaf-md-qrcode" (env))
(declare-function etaf-md-qrcode-available-p "etaf-md-qrcode" ())
(declare-function etaf-md--open-file "etaf-md-model" (path))
(declare-function etaf-md--open-media "etaf-md-model" (session kind path))
(declare-function etaf-md--open-lightbox "etaf-md-model" (session path &optional caption kind loop-p start-position))

(defun etaf-md--component-view-env (env)
  "Return the plist view helpers read, built from paint ENV."
  (let ((session (etaf-md-env-session env)))
    (list :session session
          :theme (etaf-md-env-theme env)
          :palette (etaf-md-env-palette env)
          :width (etaf-md-env-width env)
          :dir (plist-get session :dir)
          :open-url (lambda (url) (etaf-md-follow-link env url))
          :open-media (when session
                        (lambda (kind path) (etaf-md--open-media session kind path)))
          :open-lightbox (when session
                           (lambda (path &optional caption kind loop-p start-position)
                             (etaf-md--open-lightbox
                              session path caption kind loop-p start-position)))
          :open-file #'etaf-md--open-file)))

(defun etaf-md--component-ink (env key)
  "Return the theme ink for KEY on ENV's page."
  (let ((palette (etaf-md-env-palette env)))
    (or (etaf-md--palette-value palette key)
        (etaf-md--palette-value palette :ink))))

;;; ---------------------------------------------------------------------------
;;; Shared site components delegating to `etaf-doc'
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'home-box
  :name "home-box"
  :summary "首屏大块：标题、摘要、行动链接与正文"
  :attrs '((title       :type string :doc "主标题")
           (description :type string :doc "标题下的摘要")
           (href        :type string :doc "行动链接地址")
           (accent      :type accent :default primary :doc "标题的强调色")
           (background  :type surface :default raised :doc "底色"))
  :view (lambda (env) (etaf-doc-node-home-box-view (etaf-md--doc-ctx env))))

(etaf-md--define-shipped 'link-card
  :name "link-card"
  :summary "一张整块可点的链接卡片"
  :attrs '((href        :type string :required t :doc "跳转地址")
           (title       :type string :required t :doc "卡片标题")
           (description :type string :doc "标题下的说明"))
  :view (lambda (env)
          (etaf-doc-node-link-card-view (etaf-md--doc-ctx env)
                                        (list :card-tab-index 0))))

(etaf-md--define-shipped 'qrcode
  :name "qrcode"
  :summary "把一段文本画成可扫描的二维码"
  :attrs '((text  :type string :required t :doc "要编码的文本")
           (title :type string :doc "二维码上方的说明"))
  :view (lambda (env)
          (etaf-doc-node-qrcode-view
           (etaf-md--doc-ctx env)
           (list :image-view (when (etaf-md-qrcode-cached-p env)
                               (etaf-md-qrcode-view env))
                 :available-p (etaf-md-qrcode-available-p)))))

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

(etaf-md--define-shipped 'swiper
  :name "swiper"
  :summary "轮播：一页一页翻，标题或序号组成下面的切换条"
  :accepts '((slide :attrs ((title    :type string :doc "切换条上的文字")
                            (selected :type boolean :default nil :doc "默认停在这一页"))))
  :child-syntax 'markers
  :view
  (lambda (env)
    (etaf-doc-node-swiper-view
     (etaf-md--doc-ctx env) (etaf-md-children env)
     (list :slide-body-fn
           (lambda (_inner-ctx slide)
             (let* ((inner-env (etaf-md--env-narrow-lazy
                                env (lambda (avail) (max 8 (- avail 6)))))
                    (pic (etaf-md--swiper-slide-picture env slide)))
               (if pic
                   (etaf-node 'column (list :width 'stretch :cross-align 'center)
                              (list (etaf-md--media-picture
                                     pic (etaf-md--component-view-env inner-env)
                                     (max 8 (- (etaf-md-available-width inner-env) 2))
                                     14)))
                 (etaf-md--child-view inner-env slide))))))))

(etaf-md--define-shipped 'code-tree
  :name "code-tree"
  :summary "左边文件列表，右边选中文件的代码"
  :attrs '((height :type number :doc "代码区行数，超出可滚动，默认 18"))
  :accepts '((file :attrs ((title :type string :required t :doc "文件路径"))))
  :child-syntax 'markers
  :view
  (lambda (env)
    (let* ((table (plist-get (etaf-md-env-session env) :block-refs))
           (base (and (hash-table-p table)
                      (gethash (etaf-md--block-identity env) table)))
           (scroll-ref (intern (format "%s-scroll"
                                       (or base (sxhash (etaf-md--block-identity env))))))
           (files (mapcar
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
                   (etaf-md-children env))))
      (etaf-doc-node-code-tree-view
       (etaf-md--doc-ctx env) files
       (list :default-height 18 :scroll-ref scroll-ref)))))

;;; ---------------------------------------------------------------------------
;;; Markdown-specific site components: image-card, npm-badge, npm-to
;;; ---------------------------------------------------------------------------

(etaf-md--define-shipped 'image-card
  :name "image-card"
  :summary "一张带图片的卡片"
  :attrs '((src         :type string :required t :doc "图片路径，相对路径按文档解析")
           (title       :type string :doc "图片下的标题")
           (description :type string :doc "标题下的说明")
           (href        :type string :doc "整张卡片可点，跳到这个地址")
           (width       :type number :doc "图片列数上限，默认 46"))
  :view
  (lambda (env)
    (let* ((src (etaf-md-attr env :src))
           (title (etaf-md-attr env :title))
           (description (etaf-md-attr env :description))
           (href (etaf-md-attr env :href))
           (view-env (let ((ve (etaf-md--component-view-env env)))
                       (if href (plist-put (copy-sequence ve) :no-lightbox t) ve)))
           (max-columns (min (or (etaf-md-attr env :width) 46)
                             (max 20 (- (etaf-md-available-width env) 4))))
           (grid (etaf-md--media-picture-size src view-env max-columns 14))
           (columns (if grid (car grid) max-columns))
           (body (list 'ch columns))
           (muted (etaf-md--component-ink env :muted)))
      (etaf-node
       'column
       (list :width (list 'ch (+ columns 4))
             :cross-align 'start :item-gap '(lh 0)
             :background-color (etaf-md-surface env 'raised)
             :border (etaf-md--hairline env)
             :padding '((lh 1) (ch 2))
             :tab-index (when href 0)
             :pointer (when href 'hand)
             :on-press (when href (lambda () (etaf-md-follow-link env href))))
       (delq nil
             (list (etaf-md--media-picture src view-env columns 14)
                   (when (or title description) (etaf-node 'text nil (list " ")))
                   (when title
                     (etaf-node 'box (list :width body)
                                (list (etaf-node 'text (list :font-weight 'bold) (list title)))))
                   (when description
                     (etaf-node 'box (list :width body)
                                (list (etaf-node 'text (list :color muted) (list description)))))))))))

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
             (list (etaf-node 'etaf-badge (list :text "npm" :variant 'info) nil)
                   (etaf-node 'etaf-badge (list :text name :variant 'neutral) nil)
                   (when version
                     (etaf-node 'etaf-badge (list :text (format "v%s" version)
                                                  :variant 'success) nil))
                   (when downloads
                     (etaf-node 'etaf-badge (list :text (format "↓ %s" downloads)
                                                  :variant 'neutral) nil))))))))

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
        (pcase manager ('yarn (format "yarn add %s" a)) ('pnpm (format "pnpm add %s" a))
               ('bun (format "bun add %s" a)) ('deno (format "deno add %s" a)) (_ command))))
     ((string-match "\\`npm +\\(?:run-script\\|run\\) +\\(.+\\)\\'" command)
      (let ((s (match-string 1 command)))
        (pcase manager ('yarn (format "yarn %s" s)) ('pnpm (format "pnpm %s" s))
               ('bun (format "bun run %s" s)) ('deno (format "deno task %s" s)) (_ command))))
     ((string-match "\\`npm +\\(?:uninstall\\|remove\\|rm\\|un\\|unlink\\|r\\) +\\(.+\\)\\'" command)
      (let ((a (match-string 1 command)))
        (pcase manager ('yarn (format "yarn remove %s" a)) ('pnpm (format "pnpm remove %s" a))
               ('bun (format "bun remove %s" a)) ('deno (format "deno remove %s" a)) (_ command))))
     ((string-match "\\`npm +create +\\(.+\\)\\'" command)
      (let ((a (match-string 1 command)))
        (pcase manager ('yarn (format "yarn create %s" a)) ('pnpm (format "pnpm create %s" a))
               ('bun (format "bun create %s" a)) ('deno (format "deno create %s" a)) (_ command))))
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
        (pcase manager ('yarn (format "yarn dlx %s" a)) ('pnpm (format "pnpm dlx %s" a))
               ('bun (format "bunx %s" a)) ('deno (format "deno run %s" a)) (_ command))))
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
           (managers (or (seq-filter (lambda (n) (assoc n etaf-md--npm-to-managers))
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
        (etaf-node 'etaf-tabs
                   (list :items (seq-map-indexed
                                 (lambda (name idx)
                                   (list :key idx :label (cdr (assoc name etaf-md--npm-to-managers))))
                                 managers)
                         :active active :framed nil
                         :on-change (lambda (key) (etaf-md-set-block-state env :active key)))
                   nil)
        (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 0))
                              :border-top (etaf-md--hairline env))
                   (list (etaf-doc-markdown-view-block
                          synthetic (etaf-md--markdown-env env)))))))))

(provide 'etaf-md-components)
;;; etaf-md-components.el ends here
