;;; etaf-web-adapter-discourse-thread.el --- Discourse thread view & opener -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Editorial stream thread view, post card rendering, and thread opener for
;; the `etaf-web' Discourse adapter.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-cache)
(require 'etaf-web-views)
(require 'etaf-web-adapter-discourse-data)

(defun etaf-web-discourse--render-post-card (entry open-external open-link url theme max-cols &optional page-dir)
  "Render one Discourse post ENTRY: soft-tinted OP card or frameless reply."
  (let* ((pnum (plist-get entry :number))
         (op-p (eql pnum 1))
         (uname (plist-get entry :username))
         (created (plist-get entry :created))
         (likes (plist-get entry :likes))
         (replies (plist-get entry :replies))
         (doc (plist-get entry :doc))
         (fg-tok (etaf-theme-token :ui-fg "#1f2328"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#59636e"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#8c959f"))
         (accent-tok (etaf-theme-token :ui-accent "#0969da"))
         (op-bg (etaf-theme-token :web-op-bg "#f7f9fc"))
         (sel-bg (etaf-theme-token :web-selected-bg "#eef5fc"))
         (border-soft (etaf-web-discourse--border :web-border-soft "#eaeef2" 1))
         (accent-bar (etaf-web-discourse--border :ui-accent "#0969da" 3))
         (stats (mapconcat
                 #'identity
                 (delq nil
                       (list (when (> likes 0) (format "♥ %d" likes))
                             (when (> replies 0) (format "回复 %d" replies))))
                 "   ·   ")))
    (etaf-node
     'column
     (append
      (list :key (format "post-%S" (or (plist-get entry :id) pnum))
            :width 'stretch
            :item-gap '(lh 1))
      (if op-p
          (list :background-color op-bg
                :border-left accent-bar
                :padding '((lh 1) (ch 2)))
        (list :padding-top '(lh 1)
              :padding-bottom '(lh 1)
              :border-bottom border-soft)))
     (delq
      nil
      (list
       ;; Header row
       (etaf-node
        'flex (list :width 'stretch :align-items 'center
                    :justify-content 'space-between)
        (list
         (etaf-node
          'flex (list :align-items 'center :column-gap '(ch 1) :flex-wrap 'wrap)
          (delq nil
                (list
                 (etaf-node 'text (list :font-weight 'bold
                                        :color (if op-p accent-tok fg-tok))
                            (list (format "@%s" uname)))
                 (when op-p
                   (etaf-node 'box (list :background-color sel-bg
                                         :padding '((lh 0) (ch 1)))
                              (list (etaf-node 'text (list :font-weight 'bold :color accent-tok)
                                               (list "楼主")))))
                 (etaf-node 'text (list :color dim-tok) (list created)))))
         (etaf-node 'box (list :flex-shrink 0)
                    (list (etaf-node 'text (list :color dim-tok)
                                     (list (format "#%d" pnum)))))))
       ;; Post embedded Markdown body (flush inside reading column)
       (etaf-web--render-markdown-blocks
        doc
        :theme-mode theme
        :dir page-dir
        :open-link open-link
        :line-grid t
        :max-cols (max 30 (- max-cols (if op-p 4 0))))
       ;; Footer stats / reply handoff
       (when (or op-p (not (string-empty-p stats)))
         (etaf-node
          'flex (list :width 'stretch :align-items 'center
                      :justify-content 'space-between)
          (list
           (etaf-node 'text (list :color muted-tok) (list stats))
           (if op-p
               (etaf-view
                (etaf-ui-button
                 :label "在浏览器回复 (o)"
                 :variant 'ghost
                 :color accent-tok
                 :padding '((lh 0) (ch 0))
                 :on-press (lambda () (funcall open-external url))))
             (etaf-node 'text nil (list "")))))))))))

(defun etaf-web-discourse--render-thread-breadcrumb (origin cat-name cat-url posts-count
                                                            posts views navigate
                                                            muted-tok dim-tok accent-tok)
  "Render thread top breadcrumb navigation and reply/view counter."
  (etaf-node
   'flex (list :width 'stretch :align-items 'center
               :justify-content 'space-between :column-gap '(ch 2) :flex-wrap 'wrap)
   (list
    (etaf-node
     'flex (list :align-items 'center :column-gap '(ch 1))
     (delq nil
           (list
            (etaf-view
             (etaf-ui-button
              :label "← 返回话题列表" :variant 'ghost :color accent-tok
              :ref 'discourse-back-list :padding '((lh 0) (ch 0))
              :on-press (lambda () (funcall navigate (concat origin "/")))))
            (when cat-name (etaf-node 'text (list :color dim-tok) (list "/")))
            (when cat-name
              (etaf-view
               (etaf-ui-button
                :label cat-name :variant 'ghost :color muted-tok
                :padding '((lh 0) (ch 0))
                :on-press (lambda () (when cat-url (funcall navigate cat-url)))))))))
    (etaf-node 'text (list :color dim-tok)
               (list (format "%d 楼 · %s 浏览"
                             (or posts-count (length posts))
                             (etaf-web-discourse--compact-count views)))))))

(defun etaf-web-discourse--render-thread-footer (remaining loading-more posts on-more
                                                           open-external url
                                                           dim-tok accent-tok)
  "Render thread bottom pagination bar and browser reply handoff."
  (etaf-node
   'flex (list :width 'stretch :align-items 'center
               :justify-content 'space-between :padding-top '(lh 0.5))
   (list
    (if (> remaining 0)
        (etaf-view
         (etaf-ui-button
          :label (if loading-more "加载楼层中…" (format "加载后续 %d 楼 →" remaining))
          :variant 'secondary :disabled (and loading-more t)
          :ref 'discourse-load-more-posts :padding '((lh 0) (ch 1))
          :on-press on-more))
      (etaf-node 'text (list :color dim-tok)
                 (list (format "已显示全部 %d 楼" (length posts)))))
    (etaf-view
     (etaf-ui-button
      :label "在浏览器回复 (o)" :variant 'ghost :color accent-tok
      :padding '((lh 0) (ch 0))
      :on-press (lambda () (funcall open-external url)))))))

(defun etaf-web-discourse--render-thread-view (st rctx)
  "Render editorial Discourse thread Page Controller ST for RCTX."
  (let* ((vw (max 44 (or (plist-get rctx :width) 96)))
         (theme (or (plist-get rctx :theme) 'auto))
         (narrow (< vw etaf-web-discourse--narrow-breakpoint))
         (cap (or (etaf-value (plist-get st :measure-ref)) 86))
         (measure (if narrow (- vw 4) (min cap (- vw 6))))
         (title (plist-get st :title))
         (origin (plist-get st :origin))
         (url (plist-get st :url))
         (tags (plist-get st :tags))
         (created (plist-get st :created))
         (posts (etaf-value (plist-get st :posts)))
         (_media-rev (etaf-value (plist-get st :media-rev)))
         (page-dir (plist-get st :page-dir))
         (open-external (plist-get st :open-external))
         (open-link (plist-get st :open-link))
         (fg-tok (etaf-theme-token :ui-fg "#1f2328"))
         (muted-tok (etaf-theme-token :ui-muted-fg "#59636e"))
         (dim-tok (etaf-theme-token :ui-disabled-fg "#8c959f"))
         (accent-tok (etaf-theme-token :ui-accent "#0969da"))
         (border-soft (etaf-web-discourse--border :web-border-soft "#eaeef2" 1))
         (meta-sub (mapconcat
                    #'identity
                    (delq nil
                          (list (when tags
                                  (mapconcat (lambda (tg) (format "#%s" tg))
                                             (seq-take tags 5) " "))
                                (when (and (stringp created) (not (string-empty-p created)))
                                  (format "创建于 %s" created))
                                "n/p 跳楼 · u 返回"))
                    "  ·  ")))
    (etaf-node
     'column (list :width 'stretch :cross-align 'center
                   :padding (if narrow '((lh 1) (ch 1)) '((lh 1) (ch 3))))
     (list
      (etaf-node
       'column (list :width (list 'ch measure) :item-gap '(lh 1))
       (list
        (etaf-web-discourse--render-thread-breadcrumb
         origin (plist-get st :category-name) (plist-get st :category-url)
         (plist-get st :posts-count) posts (plist-get st :views)
         (plist-get st :navigate) muted-tok dim-tok accent-tok)
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0)
                       :padding-bottom '(lh 1) :border-bottom border-soft)
         (list
          (etaf-node 'text (list :font-weight 'bold :color fg-tok)
                     (list (or title "话题")))
          (etaf-node 'text (list :color dim-tok) (list meta-sub))))
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0))
         (mapcar (lambda (entry)
                   (etaf-web-discourse--render-post-card
                    entry open-external open-link url theme measure page-dir))
                 posts))
        (etaf-web-discourse--render-thread-footer
         (or (etaf-value (plist-get st :remaining)) 0)
         (etaf-value (plist-get st :loading-more))
         posts (plist-get st :on-more) open-external url dim-tok accent-tok)))))))

(defun etaf-web-discourse--thread-headings (st buf)
  "Locate rendered post `#N' positions in BUF for `goto-heading' navigation."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (save-excursion
        (goto-char (point-min))
        (cl-loop for en in (etaf-value (plist-get st :posts))
                 for idx from 0
                 for tag = (format "#%d" (plist-get en :number))
                 for pos = (when (search-forward tag nil t) (line-beginning-position))
                 when pos
                 collect (list idx (format "%s @%s" tag (plist-get en :username)) pos))))))

(defun etaf-web-discourse--thread-missing-ids (st)
  "Return unloaded post IDs from ST's `:stream-ids'."
  (let ((loaded (plist-get st :loaded-ids)))
    (cl-remove-if (lambda (id) (gethash id loaded))
                  (plist-get st :stream-ids))))

(defun etaf-web-discourse--populate-thread-state (st data centry origin page-dir)
  "Populate thread state ST from topic JSON DATA and categories CENTRY.
Return compiled initial post entries list."
  (let* ((title (or (alist-get 'title data) "话题"))
         (cat-id (alist-get 'category_id data))
         (by-id (plist-get centry :by-id))
         (cat (and by-id cat-id (gethash cat-id by-id)))
         (cat-slug (and cat (alist-get 'slug cat)))
         (ps (alist-get 'post_stream data))
         (raw-stream (alist-get 'stream ps))
         (raw-posts (alist-get 'posts ps))
         (loaded (plist-get st :loaded-ids))
         (rewriter (etaf-web--make-local-image-rewriter page-dir))
         (entries
          (when (vectorp raw-posts)
            (cl-loop for p across raw-posts
                     for pid = (alist-get 'id p)
                     do (puthash pid t loaded)
                     collect (etaf-web-discourse--compile-post-entry p origin rewriter))))
         (created (alist-get 'created_at data)))
    (plist-put st :title title)
    (plist-put st :category-name (and cat (alist-get 'name cat)))
    (plist-put st :category-url
               (and cat-id cat-slug (format "%s/c/%s/%d" origin cat-slug cat-id)))
    (plist-put st :tags (etaf-web-discourse--normalize-tags (alist-get 'tags data)))
    (plist-put st :created (if (and (stringp created) (>= (length created) 10))
                               (substring created 0 10)
                             ""))
    (plist-put st :views (or (alist-get 'views data) 0))
    (plist-put st :posts-count (or (alist-get 'posts_count data) (length entries)))
    (plist-put st :stream-ids (if (vectorp raw-stream) (append raw-stream nil) nil))
    (etaf-batch
      (etaf-set-value (plist-get st :posts) entries)
      (etaf-set-value (plist-get st :remaining)
                      (length (etaf-web-discourse--thread-missing-ids st))))
    entries))

(defun etaf-web-discourse--append-thread-posts (st data origin page-dir)
  "Append newly fetched posts from DATA into thread state ST; return added list."
  (let* ((raw (alist-get 'posts (alist-get 'post_stream data)))
         (loaded (plist-get st :loaded-ids))
         (rewriter (etaf-web--make-local-image-rewriter page-dir))
         (added
          (when (vectorp raw)
            (cl-loop for p across raw
                     for pid = (alist-get 'id p)
                     unless (gethash pid loaded)
                     do (puthash pid t loaded)
                     and collect (etaf-web-discourse--compile-post-entry p origin rewriter))))
         (all (append (etaf-value (plist-get st :posts)) added)))
    (etaf-batch
      (etaf-set-value (plist-get st :posts) all)
      (etaf-set-value (plist-get st :remaining)
                      (length (etaf-web-discourse--thread-missing-ids st))))
    added))

(defun etaf-web-discourse--make-thread-controller (st origin navigate cancel-all-fn)
  "Build Page Controller spec plist for thread state ST."
  (let ((measure-ref (plist-get st :measure-ref)))
    (list :title (plist-get st :title)
          :mode-label "Discourse"
          :render (lambda (rctx) (etaf-web-discourse--render-thread-view st rctx))
          :keys (list (list "u" (lambda () (interactive) (funcall navigate (concat origin "/")))
                            "返回话题列表"))
          :on-width (lambda (delta)
                      (let* ((cur (or (etaf-value measure-ref) 92))
                             (next (max 56 (min 120 (+ cur delta)))))
                        (etaf-set-value measure-ref next)
                        next))
          :on-headings (lambda (buf) (etaf-web-discourse--thread-headings st buf))
          :dispose cancel-all-fn)))

(defun etaf-web-discourse--open-thread (ctx route)
  "Open a Discourse thread view for CTX and ROUTE; return canceller."
  (let* ((origin (plist-get route :origin))
         (topic-id (plist-get route :topic-id))
         (url (plist-get ctx :url))
         (buf (plist-get ctx :buffer))
         (page-dir (etaf-web--page-dir url))
         (navigate (plist-get ctx :navigate))
         (on-stage (plist-get ctx :on-stage))
         (on-ready (plist-get ctx :on-ready))
         (on-error (plist-get ctx :on-error))
         (cancels nil)
         (disposed nil)
         (media-rev (etaf-ref 0 :name 'discourse-media-rev))
         (st (list :origin origin :url url :page-dir page-dir :topic-id topic-id
                   :navigate navigate
                   :open-external (plist-get ctx :open-external)
                   :open-link (plist-get ctx :open-link)
                   :measure-ref (etaf-ref 86 :name 'discourse-thread-measure)
                   :media-rev media-rev
                   :posts (etaf-ref nil :name 'discourse-posts)
                   :remaining (etaf-ref 0 :name 'discourse-remaining)
                   :loading-more (etaf-ref nil :name 'discourse-thread-more)
                   :stream-ids nil
                   :loaded-ids (make-hash-table :test #'eql))))
    (cl-labels
        ((track (c) (when (functionp c) (push c cancels)))
         (cancel-all ()
           (setq disposed t)
           (dolist (fn cancels) (etaf-web--safe-cancel fn))
           (setq cancels nil))
         (download-post-images (entries)
           (let ((urls (cl-loop for en in entries append (plist-get en :image-urls))))
             (when (and urls etaf-web-download-images)
               (track
                (etaf-web--download-images-async
                 page-dir urls
                 (lambda ()
                   (unless disposed
                     (etaf-set-value media-rev (1+ (or (etaf-value media-rev) 0)))
                     (when-let* ((rt (and (buffer-live-p buf)
                                          (etaf-runtime-for-buffer buf))))
                       (condition-case err
                           (etaf-runtime-flush rt)
                         (error (message "etaf-web-discourse: flush error: %s"
                                         (error-message-string err)))))))
                 url)))))
         (load-more-posts ()
           (let ((todo (seq-take (etaf-web-discourse--thread-missing-ids st) 20)))
             (when (and todo (not (etaf-value (plist-get st :loading-more))))
               (etaf-set-value (plist-get st :loading-more) t)
               (let ((qs (mapconcat (lambda (id) (format "post_ids[]=%d" id)) todo "&")))
                 (track
                  (etaf-web-discourse--fetch-json-async
                   (format "%s/t/%d/posts.json?%s" origin topic-id qs)
                   (lambda (data err)
                     (unless disposed
                       (etaf-set-value (plist-get st :loading-more) nil)
                       (if err
                           (message "加载后续楼层失败：%s" (or (plist-get err :message) ""))
                         (download-post-images
                          (etaf-web-discourse--append-thread-posts
                           st data origin page-dir)))))))))))
         (on-topic-loaded (centry data err)
           (unless disposed
             (if err
                 (funcall on-error err)
               (let ((entries (etaf-web-discourse--populate-thread-state
                               st data centry origin page-dir)))
                 (download-post-images entries)
                 (funcall on-ready
                          (etaf-web-discourse--make-thread-controller
                           st origin navigate #'cancel-all)))))))
      (plist-put st :on-more #'load-more-posts)
      (when on-stage (funcall on-stage 'adapter "Discourse" 0.60))
      (track
       (etaf-web-discourse--ensure-categories
        origin
        (lambda (centry)
          (unless disposed
            (track
             (etaf-web-discourse--fetch-json-async
              (format "%s/t/%d.json" origin topic-id)
              (lambda (data err) (on-topic-loaded centry data err))))))))
      #'cancel-all)))


(provide 'etaf-web-adapter-discourse-thread)
;;; etaf-web-adapter-discourse-thread.el ends here
