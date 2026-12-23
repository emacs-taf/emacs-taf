;;; etaf-web-session.el --- Navigation pipeline, tier dispatch & page install -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Asynchronous navigation state machine for `etaf-web': heading anchor jump,
;; Tier 1 reader `etaf-md' setup, Tier 2 adapter launch, Tier 3 live CDP launch
;; with hydrated-SPA classification, and page controller installation.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-shell)
(require 'etaf-md)
(require 'etaf-web-cache)
(require 'etaf-web-adapter)
(require 'etaf-web-router)
(require 'etaf-web-cdp)
(require 'etaf-web-live)
(require 'etaf-web-views)
(require 'etaf-web-nav)

;;; ---------------------------------------------------------------------------
;;; Navigation, `#anchor' jump & `etaf-md' session creation
;;; ---------------------------------------------------------------------------

(defun etaf-web--session-outline (session)
  "Return outline `(LEVEL TEXT ID)' list for SESSION from `etaf-md' or page."
  (let ((md (etaf-value (plist-get session :md-session)))
        (page (etaf-value (plist-get session :page))))
    (cond
     (md (etaf-md-outline md))
     ((listp page) (plist-get page :outline))
     (t nil))))

(defun etaf-web--locate-heading (session index)
  "Scroll SESSION's page viewport to outline heading INDEX and return position."
  (let ((buf (plist-get session :buffer))
        (md (etaf-value (plist-get session :md-session))))
    (when (buffer-live-p buf)
      (let ((pos
             (cond
              (md (etaf-md-locate md index))
              (t
               (when-let* ((outline (etaf-web--session-outline session))
                           (entry (nth index outline))
                           (id (nth 2 entry))
                           (ref (and (stringp id) (not (string-empty-p id))
                                     (intern (format "etaf-md-heading-%s" id))))
                           (rt (etaf-runtime-for-buffer buf)))
                 (when (and (etaf-runtime-mounted-p rt)
                            (etaf-runtime-host-props-for rt ref))
                   (etaf-scroll-into-view rt ref 'start)
                   (when-let* ((p (etaf-host-ref-position rt ref)))
                     (with-current-buffer buf
                       (goto-char p)
                       p))))))))
        (when pos
          (with-current-buffer buf
            (when-let* ((win (get-buffer-window buf t)))
              (set-window-point win pos)
              (set-window-start win (point-min) t)))
          (plist-put session :heading-index index))
        pos))))

(defun etaf-web--jump-anchor (session fragment)
  "Scroll SESSION's page viewport to the heading matching FRAGMENT."
  (let ((buf (plist-get session :buffer))
        (outline (etaf-web--session-outline session)))
    (when (and (buffer-live-p buf) outline fragment (not (string-empty-p fragment)))
      (let* ((decoded (or (ignore-errors (url-unhex-string fragment)) fragment))
             (norm (downcase decoded))
             (norm-raw (downcase fragment))
             (idx (cl-position-if
                   (lambda (entry)
                     (let ((text (downcase (or (nth 1 entry) "")))
                           (id (downcase (or (nth 2 entry) ""))))
                       (or (equal id norm)
                           (equal id norm-raw)
                           (equal text norm)
                           (string-match-p (regexp-quote norm) id))))
                   outline)))
        (when idx
          (etaf-web--locate-heading session idx))))))

(defun etaf-web--open-in-external-browser (url)
  "Open URL via `etaf-web-external-browser-function' or `browse-url'."
  (when (and (stringp url) (not (string-empty-p url)))
    (if (functionp etaf-web-external-browser-function)
        (funcall etaf-web-external-browser-function url)
      (browse-url url))))

(defun etaf-web--make-md-session-from-text (session text title)
  "Build an `etaf-md-create' session from Markdown TEXT inside browser SESSION."
  (let ((theme-mode (etaf-value (plist-get session :theme-mode))))
    (etaf-md-create
     :text (or text "")
     :title title
     :theme (if (eq theme-mode 'auto) 'auto theme-mode)
     :link-hover nil
     :heading-underline nil
     :on-link
     (lambda (url)
       (cond
        ((string-prefix-p "browser:" url)
         (etaf-web--open-in-external-browser
          (substring url (length "browser:")))
         t)
        ((string-prefix-p "#" url)
         (etaf-web--jump-anchor session (substring url 1))
         t)
        ((etaf-web--http-url-p url)
         (let* ((frag (and (string-match "#\\(.+\\)\\'" url)
                           (match-string 1 url))))
           (etaf-web--navigate session url :push t :fragment frag))
         t)
        (t nil))))))

(defun etaf-web--make-md-session (session index-file title)
  "Build an `etaf-md-create' session for INDEX-FILE inside browser SESSION."
  (let* ((theme-mode (etaf-value (plist-get session :theme-mode)))
         (md (etaf-md-create
              :file index-file
              :title title
              :theme (if (eq theme-mode 'auto) 'auto theme-mode)
              :link-hover nil
              :heading-underline nil
              :on-link
              (lambda (url)
                (cond
                 ((string-prefix-p "browser:" url)
                  (etaf-web--open-in-external-browser
                   (substring url (length "browser:")))
                  t)
                 ((string-prefix-p "#" url)
                  (etaf-web--jump-anchor session (substring url 1))
                  t)
                 ((etaf-web--http-url-p url)
                  (let* ((frag (and (string-match "#\\(.+\\)\\'" url)
                                    (match-string 1 url))))
                    (etaf-web--navigate session url :push t :fragment frag))
                  t)
                 (t nil))))))
    md))

(defun etaf-web--make-reader-page (canonical title md)
  "Wrap Tier 1 `etaf-md' session MD in a uniform Page Controller."
  (etaf-web--make-page-controller
   :tier 't1
   :adapter nil
   :mode-label nil
   :url canonical
   :title title
   :md-session md
   :render (lambda (_ctx) (etaf-md-view md))
   :on-theme (lambda (next) (etaf-md-set-theme md next))
   :on-width (lambda (delta) (etaf-md-adjust-width md delta))))

(defun etaf-web--install-page (session gen canonical page cached restore-scroll fragment)
  "Commit ready PAGE controller onto SESSION if generation GEN is still current."
  (when (and (eql gen (plist-get session :generation))
             (buffer-live-p (plist-get session :buffer)))
    (let* ((old-page (etaf-value (plist-get session :page)))
           (page-url (or (plist-get page :url) canonical))
           (title (or (plist-get page :title)
                      (car (etaf-web--url-parts page-url))))
           (md (plist-get page :md-session))
           (idx (plist-get session :history-index))
           (hist (plist-get session :history)))
      (unless (eq old-page page)
        (etaf-web--dispose-page-controller old-page))
      (when (and (integerp idx) (>= idx 0) (< idx (length hist)))
        (plist-put (nth idx hist) :title title))
      (etaf-web--finish-progress-bar session)
      (etaf-batch
        (etaf-set-value (plist-get session :url) page-url)
        (etaf-set-value (plist-get session :title) title)
        (etaf-set-value (plist-get session :cached) cached)
        (etaf-set-value (plist-get session :page) page)
        (etaf-set-value (plist-get session :md-session) md)
        (etaf-set-value (plist-get session :md-gen)
                        (1+ (or (etaf-value (plist-get session :md-gen)) 0)))
        (etaf-set-value (plist-get session :stage-label)
                        (or (plist-get page :mode-label)
                            (if cached "缓存" "完成")))
        (etaf-set-value (plist-get session :phase) 'ready)
        (etaf-web--bump-chrome-if-focused session))
      (let ((buf (plist-get session :buffer)))
        (when (buffer-live-p buf)
          (let ((new-host (car (etaf-web--url-parts page-url))))
            (when (and (stringp new-host)
                       (not (string-empty-p new-host))
                       (not (equal new-host (plist-get session :buffer-host))))
              (plist-put session :buffer-host new-host)
              (with-current-buffer buf
                (rename-buffer (etaf-web--buffer-name-for-source page-url) t))))
          (when-let* ((rt (etaf-runtime-for-buffer buf)))
            (etaf-runtime-flush rt))
          (cond
           (restore-scroll
            (etaf-web--restore-scroll-position
             session (car restore-scroll) (cdr restore-scroll)))
           (fragment
            (unless (etaf-web--jump-anchor session fragment)
              (etaf-web--restore-scroll-position session 0 nil)))
           (t
            (etaf-web--restore-scroll-position session 0 nil))))))))

(defun etaf-web--commit-error (session gen err-info)
  "Commit error card ERR-INFO onto SESSION if generation GEN is still current."
  (when (and (eql gen (plist-get session :generation))
             (buffer-live-p (plist-get session :buffer)))
    (etaf-web--stop-anim session)
    (plist-put session :progress-display 0.0)
    (etaf-batch
      (etaf-set-value (plist-get session :error-info) err-info)
      (etaf-set-value (plist-get session :stage-label) "失败")
      (etaf-set-value (plist-get session :phase) 'error)
      (etaf-web--bump-chrome-if-focused session))
    (when-let* ((rt (etaf-runtime-for-buffer (plist-get session :buffer))))
      (etaf-runtime-flush rt))))

(defun etaf-web--make-link-handler (session)
  "Return standard link activation callback for browser SESSION."
  (lambda (url)
    (cond
     ((string-prefix-p "browser:" url)
      (etaf-web--open-in-external-browser
       (substring url (length "browser:")))
      t)
     ((string-prefix-p "#" url)
      (etaf-web--jump-anchor session (substring url 1))
      t)
     ((etaf-web--http-url-p url)
      (let* ((frag (and (string-match "#\\(.+\\)\\'" url)
                        (match-string 1 url))))
        (etaf-web--navigate session url :push t :fragment frag))
      t)
     (t nil))))

(defun etaf-web--start-adapter (session job gen adapter canonical headers html dom
                                        force restore-scroll fragment on-stage)
  "Launch Tier 2 ADAPTER for SESSION under JOB and generation GEN.
Returns non-nil when ADAPTER claimed the load, or nil to fall back to Tier 1."
  (let* ((adapter-name (plist-get adapter :name))
         (adapter-label (plist-get adapter :label))
         (open-fn (plist-get adapter :open))
         (ctx (list :url canonical
                    :headers headers
                    :html html
                    :dom dom
                    :force force
                    :buffer (plist-get session :buffer)
                    :theme-mode (plist-get session :theme-mode)
                    :sidebar-width-px (plist-get session :sidebar-width-px)
                    :docs-measure (plist-get session :docs-measure)
                    :open-link (etaf-web--make-link-handler session)
                    :make-md (lambda (text title &optional index-file)
                               (if (and index-file (file-readable-p index-file))
                                   (etaf-web--make-md-session session index-file title)
                                 (etaf-web--make-md-session-from-text session text title)))
                    :focus-input (lambda (ref)
                                   (when-let* ((buf (plist-get session :buffer))
                                               (rt (and (buffer-live-p buf)
                                                        (etaf-runtime-for-buffer buf))))
                                     (etaf-runtime-flush rt)
                                     (etaf-text-input-begin rt ref)))
                    :navigate (lambda (target &rest opts)
                                (apply #'etaf-web--navigate session target
                                       :push (if (plist-member opts :push)
                                                 (plist-get opts :push)
                                               t)
                                       opts))
                    :open-external #'etaf-web--open-in-external-browser
                    :on-stage on-stage
                    :on-ready
                    (lambda (spec)
                      (let ((page (if (and (listp spec) (plist-get spec :tier))
                                      spec
                                    (etaf-web--make-page-controller
                                     :tier 't2
                                     :adapter adapter-name
                                     :mode-label (or (plist-get spec :mode-label)
                                                     adapter-label)
                                     :url (or (plist-get spec :url) canonical)
                                     :title (plist-get spec :title)
                                     :render (plist-get spec :render)
                                     :keys (plist-get spec :keys)
                                     :own-scroll (plist-get spec :own-scroll)
                                     :outline (plist-get spec :outline)
                                     :on-reload (plist-get spec :on-reload)
                                     :on-theme (plist-get spec :on-theme)
                                     :on-width (plist-get spec :on-width)
                                     :on-headings (plist-get spec :on-headings)
                                     :dispose (plist-get spec :dispose)
                                     :md-session (plist-get spec :md-session)))))
                        (etaf-web--install-page
                         session gen canonical page
                         (plist-get spec :cached) restore-scroll fragment)))
                    :on-error
                    (lambda (err-info)
                      (etaf-web--commit-error
                       session gen
                       (if (stringp err-info)
                           (list :kind 'adapter :message err-info
                                 :url canonical :has-cache nil)
                         err-info))))))
    (when on-stage
      (funcall on-stage 'adapter adapter-label 0.45))
    (condition-case err
        (let ((result (funcall open-fn ctx)))
          (if (eq result 'fallback)
              nil
            (when (functionp result)
              (etaf-web--job-add-cancel job result))
            t))
      (error
       (etaf-web--commit-error
        session gen
        (list :kind 'adapter
              :message (format "站型适配器 %s 失败: %s"
                               adapter-label (error-message-string err))
              :url canonical
              :has-cache nil))
       t))))

(defconst etaf-web--content-ssg-regexp
  (concat
   "vuepress\\|vitepress\\|hexo\\|hugo\\|astro\\|jekyll\\|ghost\\|"
   "wordpress\\|docusaurus\\|nextra\\|gatsby\\|eleventy\\|pelican\\|"
   "zola\\|mkdocs\\|sphinx\\|starlight\\|gitbook\\|antora\\|fumadocs")
  "Generator metadata pattern identifying content/blog/documentation SSGs.")

(defun etaf-web--content-ssg-p (dom)
  "Return non-nil when DOM `<meta name=\"generator\">' names a content SSG."
  (cl-some (lambda (g)
             (string-match-p etaf-web--content-ssg-regexp (downcase g)))
           (etaf-web--meta-generators dom)))

(defun etaf-web--classify-hydrated-page
    (session job gen canonical html ir force restore-scroll fragment
             on-stage on-ready on-images)
  "Classify post-hydration HTML + IR in `auto' mode; return non-nil if claimed.
Routes hydrated pages with a matching Tier 2 archetype (e.g. SPA docs) to that
adapter, and routes hydrated content/blog/article pages (substantive prose with
no dominant interactive app controls in `<main>') to Tier 1 `etaf-md' reading
view with disk caching and async image backfill.  Returns nil for true
interactive web apps or canvas/challenge pages so Tier 3 Live CDP keeps them."
  (when (eql gen (plist-get session :generation))
    (let* ((canvas-ratio (or (and (listp ir) (plist-get ir :canvasRatio)) 0))
           (challenge (and (listp ir) (plist-get ir :challenge))))
      (unless (or (>= canvas-ratio 0.45) challenge)
        (let* ((route1 (etaf-web--route-html canonical nil html 'auto))
               (adapter (plist-get route1 :adapter))
               (dom (plist-get route1 :dom)))
          (or
           ;; 1. Post-hydration Tier 2 site-archetype match (e.g. JS-rendered docs).
           (and adapter
                (etaf-web--start-adapter
                 session job gen adapter canonical nil html dom
                 force restore-scroll fragment on-stage))
           ;; 2. Content/blog/article page vs interactive web application.
           (let* ((metrics (and (listp ir) (plist-get ir :appMetrics)))
                  (main-inputs (or (plist-get metrics :mainInputs) 0))
                  (main-widgets (or (plist-get metrics :mainWidgets) 0))
                  (main-buttons (or (plist-get metrics :mainButtons) 0))
                  (main-forms (or (plist-get metrics :mainForms) 0))
                  (interactive-score (+ main-inputs
                                        (* 2 main-widgets)
                                        main-forms
                                        (if (>= main-buttons 2) main-buttons 0)))
                  (page-dir (etaf-web--page-dir canonical))
                  (rewriter (etaf-web--make-local-image-rewriter page-dir))
                  (compiled (etaf-web--compile html :base-url canonical
                                               :image-rewriter rewriter))
                  (md (plist-get compiled :markdown))
                  (title (or (plist-get compiled :title)
                             (and (listp ir) (plist-get ir :title))
                             (car (etaf-web--url-parts canonical))))
                  (thin (etaf-web--markdown-thin-p md))
                  (prose-len (length (etaf-web--prose-text md)))
                  (ssg-p (etaf-web--content-ssg-p
                          (or dom (etaf-web--parse-html html)))))
             (when (and (not thin)
                        (or (zerop interactive-score)
                            (and ssg-p
                                 (zerop main-inputs)
                                 (zerop main-widgets)
                                 (>= prose-len 300))))
               (etaf-web--write-and-finish
                job canonical page-dir html md title nil
                on-stage on-ready on-images)
               t))))))))

(defun etaf-web--start-live (session job gen canonical restore-scroll fragment on-stage
                                     &optional on-hydrated)
  "Launch Tier 3 Live CDP view for SESSION under JOB and generation GEN.
When ON-HYDRATED is non-nil (in `auto' mode), invokes it with `(HTML IR)' after
initial hydration so content/docs pages can route to Tier 1/2."
  (let ((cancel
         (etaf-web-live--open
          (list :url canonical
                :buffer (plist-get session :buffer)
                :sidebar-width-px (plist-get session :sidebar-width-px)
                :open-external #'etaf-web--open-in-external-browser
                :on-hydrated on-hydrated
                :on-reader (lambda ()
                             (etaf-web--navigate session canonical
                                                 :push nil :force t :mode 'reader))
                :on-url-change (lambda (next-url next-title)
                                 (when (and (eql gen (plist-get session :generation))
                                            (buffer-live-p (plist-get session :buffer)))
                                   (etaf-batch
                                     (etaf-set-value (plist-get session :url) next-url)
                                     (when next-title
                                       (etaf-set-value (plist-get session :title) next-title)))))
                :on-stage on-stage
                :on-ready (lambda (page)
                            (etaf-web--install-page
                             session gen canonical page nil restore-scroll fragment))
                :on-error (lambda (err-info)
                            (etaf-web--commit-error session gen err-info))))))
    (when (functionp cancel)
      (etaf-web--job-add-cancel job cancel))
    t))

(defun etaf-web--prepare-navigation-state (session canonical eff-mode push)
  "Reset SESSION state, cancel active job, and push history for CANONICAL."
  (when push
    (etaf-web--save-scroll-position session))
  (when-let* ((old-job (plist-get session :active-job)))
    (etaf-web--cancel-job old-job)
    (plist-put session :active-job nil))
  (when push
    (let* ((hist (plist-get session :history))
           (idx (or (plist-get session :history-index) -1))
           (prefix (if (>= idx 0) (seq-take hist (1+ idx)) nil))
           (entry (list :url canonical :title nil :scroll-offset 0 :point nil)))
      (plist-put session :history (append prefix (list entry)))
      (plist-put session :history-index (length prefix))))
  (etaf-web--record-url-history canonical)
  (plist-put session :heading-index nil)
  (plist-put session :progress-target 0.15)
  (plist-put session :progress-display 0.08)
  (etaf-batch
    (etaf-set-value (plist-get session :url) canonical)
    (etaf-set-value (plist-get session :render-mode) eff-mode)
    (etaf-set-value (plist-get session :address-editing) nil)
    (etaf-set-value (plist-get session :address-draft) canonical)
    (etaf-set-value (plist-get session :error-info) nil)
    (etaf-set-value (plist-get session :phase) 'loading)
    (etaf-set-value (plist-get session :stage-label) "抓取中")
    (etaf-set-value (plist-get session :cached) nil))
  (etaf-web--sync-history-refs session)
  (etaf-web--start-anim session))

(defun etaf-web--make-stage-handler (session gen)
  "Return stage progress callback for SESSION at navigation generation GEN."
  (lambda (_stage label prog)
    (when (and (eql gen (plist-get session :generation))
               (buffer-live-p (plist-get session :buffer)))
      (plist-put session :progress-target prog)
      (unless (equal (etaf-value (plist-get session :stage-label)) label)
        (etaf-set-value (plist-get session :stage-label) label))
      (when (and (eq (etaf-value (plist-get session :phase)) 'loading)
                 (not (equal label "缓存")))
        (etaf-web--patch-progress-hosts session)))))

(defun etaf-web--start-reader-load (session source canonical eff-mode gen
                                            force restore-scroll fragment on-stage)
  "Start Tier 1 reader/HTML-routed load for SESSION and return its load job."
  (let ((on-reader-ready
         (lambda (info)
           (when (and (eql gen (plist-get session :generation))
                      (buffer-live-p (plist-get session :buffer)))
             (let* ((index-file (plist-get info :index-file))
                    (title (or (plist-get info :title)
                               (car (etaf-web--url-parts canonical))))
                    (cached (plist-get info :cached))
                    (md (etaf-web--make-md-session session index-file title))
                    (page (etaf-web--make-reader-page canonical title md)))
               (etaf-web--install-page
                session gen canonical page cached restore-scroll fragment)))))
        (on-reader-images
         (lambda (_index-file)
           (when (and (eql gen (plist-get session :generation))
                      (buffer-live-p (plist-get session :buffer))
                      (eq (etaf-value (plist-get session :phase)) 'ready))
             (let* ((buf (plist-get session :buffer))
                    (rt (etaf-runtime-for-buffer buf))
                    (pt (with-current-buffer buf (point)))
                    (off (etaf-web--current-scroll-offset rt)))
               (when-let* ((md (etaf-value (plist-get session :md-session))))
                 (condition-case err
                     (progn
                       (etaf-md-refresh md)
                       (when rt (etaf-runtime-flush rt)))
                   (error
                    (message "etaf-web: image refresh error: %s"
                             (error-message-string err))))
                 (etaf-web--restore-scroll-position session off pt)))))))
    (etaf-web--load-page-async
     source
     :force force
     :on-html
     (unless (eq eff-mode 'reader)
       (lambda (headers html url load-job)
         (when (eql gen (plist-get session :generation))
           (let* ((route1 (etaf-web--route-html url headers html eff-mode))
                  (adapter (plist-get route1 :adapter)))
             (when adapter
               (etaf-web--start-adapter
                session load-job gen adapter url headers html
                (plist-get route1 :dom)
                force restore-scroll fragment on-stage))))))
     :on-script-shell
     (when (and (eq eff-mode 'auto)
                (null etaf-web-render-command)
                (etaf-web-cdp-available-p))
       (lambda (url load-job)
         (when (eql gen (plist-get session :generation))
           (etaf-web--start-live
            session load-job gen url restore-scroll fragment on-stage
            (lambda (hyd-html hyd-ir)
              (etaf-web--classify-hydrated-page
               session load-job gen url hyd-html hyd-ir
               force restore-scroll fragment on-stage
               on-reader-ready on-reader-images))))))
     :on-stage on-stage
     :on-ready on-reader-ready
     :on-images on-reader-images
     :on-error (lambda (err-info) (etaf-web--commit-error session gen err-info)))))

(cl-defun etaf-web--navigate (session source &key push force restore-scroll fragment mode)
  "Load SOURCE inside browser SESSION asynchronously.
When PUSH is non-nil, records a new history entry (truncating forward stack).
When FORCE is non-nil, bypasses cache.  RESTORE-SCROLL is `(SCROLL . POINT)'.
Optional FRAGMENT jumps to the matching heading after the page renders.
Optional MODE overrides rendering mode (`auto', `reader', `adapter', `live')."
  (let* ((validated (etaf-web--validate-source source))
         (canonical (plist-get validated :canonical))
         (route0 (etaf-web--route-url canonical mode))
         (eff-mode (plist-get route0 :mode))
         (url-adapter (plist-get route0 :adapter)))
    (etaf-web--prepare-navigation-state session canonical eff-mode push)
    (let* ((gen (1+ (or (plist-get session :generation) 0)))
           (on-stage (etaf-web--make-stage-handler session gen))
           (job nil))
      (plist-put session :generation gen)
      (cond
       ((and (eq eff-mode 'live) (etaf-web--http-url-p canonical))
        (let ((ljob (etaf-web--load-job-create)))
          (etaf-web--start-live
           session ljob gen canonical restore-scroll fragment on-stage)
          (setq job ljob)))
       (url-adapter
        (let ((ajob (etaf-web--load-job-create)))
          (when (etaf-web--start-adapter
                 session ajob gen url-adapter canonical nil nil nil
                 force restore-scroll fragment on-stage)
            (setq job ajob)))))
      (unless job
        (setq job (etaf-web--start-reader-load
                   session source canonical eff-mode gen
                   force restore-scroll fragment on-stage)))
      (plist-put session :active-job job)
      job)))

;;; ---------------------------------------------------------------------------
;;; Address bar completion
;;; ---------------------------------------------------------------------------

(defun etaf-web--address-capf ()
  "Completion-at-point function offering visited URL history in address bar."
  (let ((bounds (cons (line-beginning-position) (line-end-position))))
    (list (car bounds) (cdr bounds) etaf-web--url-history :exclusive 'no)))


(provide 'etaf-web-session)
;;; etaf-web-session.el ends here
