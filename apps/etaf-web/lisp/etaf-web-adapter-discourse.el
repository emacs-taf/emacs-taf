;;; etaf-web-adapter-discourse.el --- Tier 2 Discourse forum adapter -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Tier 2 Discourse forum adapter list opener, top-level dispatch, and
;; registry entry for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-cache)
(require 'etaf-web-adapter)
(require 'etaf-web-router)
(require 'etaf-web-views)
(require 'etaf-web-adapter-discourse-data)
(require 'etaf-web-adapter-discourse-views)
(require 'etaf-web-adapter-discourse-thread)

;;; ---------------------------------------------------------------------------
;;; Openers (List & Thread) + Registration
;;; ---------------------------------------------------------------------------

(defun etaf-web-discourse--window-metrics (buf)
  "Return `(WIDTH-COLS WIDTH-PX CHAR-WIDTH)' for Discourse buffer BUF."
  (let* ((win (and (buffer-live-p buf) (get-buffer-window buf t)))
         (live (window-live-p win))
         (w (if live (window-body-width win) 96))
         (cell-w (car (etaf-web--cell-metrics)))
         (px (if live (window-body-width win t) (* w cell-w)))
         (cw (if (and live (> w 0) (> px 0))
                 (/ (float px) w)
               (float cell-w))))
    (list w px cw)))

(defun etaf-web-discourse--make-list-controls (buf sidebar-width-ref
                                                   collapsed-ref drawer-open-ref)
  "Return `(TOGGLE-FN . STEP-FN)' for Discourse sidebar controls."
  (cons
   (lambda ()
     (interactive)
     (let ((vw (nth 0 (etaf-web-discourse--window-metrics buf))))
       (if (< vw etaf-web-discourse--wide-breakpoint)
           (etaf-set-value drawer-open-ref (not (etaf-value drawer-open-ref)))
         (etaf-set-value collapsed-ref (not (etaf-value collapsed-ref))))))
   (lambda (delta-cols)
     (let* ((m (etaf-web-discourse--window-metrics buf))
            (vw (nth 0 m))
            (vw-px (nth 1 m))
            (cw (nth 2 m))
            (min-px (round (* etaf-web-discourse--min-sidebar-cols cw)))
            (max-px (max (+ min-px (round (* 6 cw))) (round (* 0.36 vw-px))))
            (default-cols (max etaf-web-discourse--default-sidebar-cols
                               (min 34 (round (* 0.17 vw)))))
            (cur (or (etaf-value sidebar-width-ref) (round (* default-cols cw))))
            (next (max min-px (min max-px (+ cur (round (* delta-cols cw)))))))
       (when (>= vw etaf-web-discourse--wide-breakpoint)
         (etaf-set-value collapsed-ref nil)
         (etaf-set-value sidebar-width-ref next)
         (message "侧栏宽度: %d 列" (round (/ (float next) cw))))))))

(defun etaf-web-discourse--make-list-state (ctx route)
  "Create initial Discourse topic list state and `(TOGGLE . STEP)' controls."
  (let* ((origin (plist-get route :origin))
         (site-info (gethash origin etaf-web-discourse--known-origins))
         (site-title (or (plist-get site-info :title) (car (etaf-web--url-parts origin))))
         (sidebar-width-ref (or (plist-get ctx :sidebar-width-px)
                                (etaf-ref nil :name 'discourse-sidebar-width)))
         (collapsed-ref (etaf-ref nil :name 'discourse-collapsed))
         (drawer-open-ref (etaf-ref nil :name 'discourse-drawer-open))
         (controls (etaf-web-discourse--make-list-controls
                    (plist-get ctx :buffer) sidebar-width-ref
                    collapsed-ref drawer-open-ref))
         (init-search (or (plist-get route :search) ""))
         (st (list :origin origin
                   :site-title site-title
                   :site-desc (plist-get site-info :description)
                   :navigate (plist-get ctx :navigate)
                   :sidebar-width-ref sidebar-width-ref
                   :collapsed-ref collapsed-ref
                   :drawer-open-ref drawer-open-ref
                   :on-toggle-sidebar (car controls)
                   :tab (etaf-ref (or (plist-get route :tab) 'latest) :name 'discourse-tab)
                   :category-id (etaf-ref (plist-get route :category-id) :name 'discourse-cat)
                   :category-path (plist-get route :category-path)
                   :categories (etaf-ref nil :name 'discourse-cats)
                   :by-id (make-hash-table :test #'eql)
                   :topics (etaf-ref nil :name 'discourse-topics)
                   :selected (etaf-ref 0 :name 'discourse-selected)
                   :query-ref (etaf-ref init-search :name 'discourse-query)
                   :active-search (etaf-ref init-search :name 'discourse-active-search)
                   :more-url (etaf-ref nil :name 'discourse-more-url)
                   :page-num (etaf-ref 1 :name 'discourse-page-num)
                   :loading-more (etaf-ref nil :name 'discourse-loading-more))))
    (cons st controls)))

(defun etaf-web-discourse--merge-topics (existing incoming)
  "Merge INCOMING topic list onto EXISTING deduplicating by `:id'."
  (let ((seen (make-hash-table :test #'eql))
        (merged nil))
    (dolist (tp existing)
      (puthash (plist-get tp :id) t seen)
      (push tp merged))
    (dolist (tp incoming)
      (unless (gethash (plist-get tp :id) seen)
        (puthash (plist-get tp :id) t seen)
        (push tp merged)))
    (nreverse merged)))

(defun etaf-web-discourse--select-topic-delta (st buf delta)
  "Move selected Discourse topic row in ST by DELTA and focus it in BUF."
  (let* ((topics (etaf-value (plist-get st :topics)))
         (len (length topics)))
    (when (> len 0)
      (let ((next (max 0 (min (1- len)
                              (+ (or (etaf-value (plist-get st :selected)) 0) delta)))))
        (etaf-set-value (plist-get st :selected) next)
        (when-let* ((rt (and (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
          (etaf-runtime-flush rt)
          (condition-case _err
              (etaf-focus rt (intern (format "discourse-topic-%d" next)))
            ((etaf-event-error etaf-runtime-error) nil)))))))

(defun etaf-web-discourse--make-list-controller (st buf focus-input toggle-sidebar
                                                    step-sidebar load-list-fn cancel-all-fn)
  "Build Page Controller spec plist for Discourse topic list ST."
  (list :title (plist-get st :site-title)
        :mode-label "Discourse"
        :own-scroll t
        :render (lambda (rctx) (etaf-web-discourse--render-list-view st rctx))
        :keys (list (list "/" (lambda () (interactive)
                                (funcall focus-input 'discourse-search-input))
                          "搜索话题")
                    (list "s" toggle-sidebar "切换论坛导航栏")
                    (list "[" (lambda () (interactive) (funcall step-sidebar -4))
                          "缩窄侧栏")
                    (list "]" (lambda () (interactive) (funcall step-sidebar 4))
                          "加宽侧栏")
                    (list "n" (lambda () (interactive)
                                (etaf-web-discourse--select-topic-delta st buf 1))
                          "下一话题")
                    (list "p" (lambda () (interactive)
                                (etaf-web-discourse--select-topic-delta st buf -1))
                          "上一话题"))
        :on-headings (lambda (_buf) nil)
        :on-reload (lambda ()
                     (funcall load-list-fn
                              (etaf-value (plist-get st :tab))
                              (etaf-value (plist-get st :category-id))
                              (plist-get st :category-path)
                              (etaf-value (plist-get st :active-search))))
        :dispose cancel-all-fn))

(defun etaf-web-discourse--apply-list-data (st origin tab cat-id cat-path query data)
  "Apply parsed list JSON DATA into Discourse list state ST."
  (let ((parsed (etaf-web-discourse--parse-list-payload data origin (plist-get st :by-id))))
    (etaf-batch
      (etaf-set-value (plist-get st :tab) tab)
      (etaf-set-value (plist-get st :category-id) cat-id)
      (etaf-set-value (plist-get st :active-search) (or query ""))
      (etaf-set-value (plist-get st :topics) (plist-get parsed :topics))
      (etaf-set-value (plist-get st :more-url) (plist-get parsed :more-url))
      (etaf-set-value (plist-get st :selected) 0)
      (etaf-set-value (plist-get st :page-num) 1)
      (etaf-set-value (plist-get st :loading-more) nil))
    (plist-put st :category-path cat-path)))

(defun etaf-web-discourse--apply-more-data (st origin data)
  "Merge next-page list JSON DATA into Discourse list state ST."
  (let* ((parsed (etaf-web-discourse--parse-list-payload data origin (plist-get st :by-id)))
         (merged (etaf-web-discourse--merge-topics
                  (etaf-value (plist-get st :topics))
                  (plist-get parsed :topics))))
    (etaf-batch
      (etaf-set-value (plist-get st :topics) merged)
      (etaf-set-value (plist-get st :more-url) (plist-get parsed :more-url))
      (etaf-set-value (plist-get st :page-num)
                      (1+ (or (etaf-value (plist-get st :page-num)) 1))))))

(defun etaf-web-discourse--open-list (ctx route)
  "Open a Discourse topic list view for CTX and ROUTE; return canceller."
  (let* ((origin (plist-get route :origin))
         (init-tab (or (plist-get route :tab) 'latest))
         (init-cat-id (plist-get route :category-id))
         (init-cat-path (plist-get route :category-path))
         (init-search (plist-get route :search))
         (focus-input (plist-get ctx :focus-input))
         (buf (plist-get ctx :buffer))
         (on-stage (plist-get ctx :on-stage))
         (on-ready (plist-get ctx :on-ready))
         (on-error (plist-get ctx :on-error))
         (built (etaf-web-discourse--make-list-state ctx route))
         (st (car built))
         (toggle-sidebar (cadr built))
         (step-sidebar (cddr built))
         (cancels nil)
         (disposed nil)
         (ready-sent nil))
    (cl-labels
        ((track (c) (when (functionp c) (push c cancels)))
         (cancel-all ()
           (setq disposed t)
           (dolist (fn cancels) (etaf-web--safe-cancel fn))
           (setq cancels nil))
         (commit-ready ()
           (unless (or disposed ready-sent)
             (setq ready-sent t)
             (funcall on-ready
                      (etaf-web-discourse--make-list-controller
                       st buf focus-input toggle-sidebar step-sidebar
                       #'load-list #'cancel-all))))
         (load-list (tab cat-id cat-path query)
           (let ((endpoint (etaf-web-discourse--endpoint-for-list
                            origin tab cat-id cat-path query 0)))
             (when (and on-stage (not ready-sent))
               (funcall on-stage 'adapter "Discourse" 0.65))
             (track
              (etaf-web-discourse--fetch-json-async
               endpoint
               (lambda (data err)
                 (unless disposed
                   (if err
                       (if ready-sent
                           (message "%s" (or (plist-get err :message) "加载失败"))
                         (funcall on-error err))
                     (etaf-web-discourse--apply-list-data
                      st origin tab cat-id cat-path query data)
                     (commit-ready))))))))
         (load-more ()
           (let ((more (etaf-value (plist-get st :more-url))))
             (when (and more (not (etaf-value (plist-get st :loading-more))))
               (etaf-set-value (plist-get st :loading-more) t)
               (track
                (etaf-web-discourse--fetch-json-async
                 (etaf-web-discourse--more-json-url origin more)
                 (lambda (data err)
                   (unless disposed
                     (etaf-set-value (plist-get st :loading-more) nil)
                     (if err
                         (message "加载更多失败：%s" (or (plist-get err :message) ""))
                       (etaf-web-discourse--apply-more-data st origin data))))))))))
      (plist-put st :on-tab
                 (lambda (next-tab)
                   (if (eq next-tab 'categories)
                       (etaf-set-value (plist-get st :tab) 'categories)
                     (load-list next-tab nil nil ""))))
      (plist-put st :on-category (lambda (cid slug) (load-list 'latest cid slug "")))
      (plist-put st :on-search
                 (lambda (text)
                   (let ((q (string-trim (or text ""))))
                     (etaf-set-value (plist-get st :query-ref) q)
                     (load-list (etaf-value (plist-get st :tab))
                                (if (string-empty-p q) (etaf-value (plist-get st :category-id)) nil)
                                (if (string-empty-p q) (plist-get st :category-path) nil)
                                q))))
      (plist-put st :on-more #'load-more)
      (track
       (etaf-web-discourse--ensure-categories
        origin
        (lambda (centry)
          (unless disposed
            (plist-put st :by-id (plist-get centry :by-id))
            (etaf-set-value (plist-get st :categories) (plist-get centry :categories))
            (if (eq init-tab 'categories)
                (commit-ready)
              (load-list init-tab init-cat-id init-cat-path init-search))))))
      #'cancel-all)))


(defun etaf-web-discourse--open (ctx)
  "Entry point for Discourse Tier 2 adapter given load context CTX."
  (let ((route (etaf-web-discourse--parse-route (plist-get ctx :url))))
    (pcase (plist-get route :kind)
      ('list (etaf-web-discourse--open-list ctx route))
      ('thread (etaf-web-discourse--open-thread ctx route))
      (_ 'fallback))))

(etaf-web-register-adapter
 :name 'discourse
 :label "Discourse"
 :priority 40
 :match-url #'etaf-web-discourse--match-url-p
 :match-html #'etaf-web-discourse--match-html-p
 :open #'etaf-web-discourse--open)

(provide 'etaf-web-adapter-discourse)
;;; etaf-web-adapter-discourse.el ends here
