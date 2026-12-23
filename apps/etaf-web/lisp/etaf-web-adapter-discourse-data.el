;;; etaf-web-adapter-discourse-data.el --- Discourse route detection, JSON fetch & data normalization -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Discourse forum URL/HTML detection, async JSON fetching, topic/category
;; normalization, and post fragment compilation for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'parse-time)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-web-compile)
(require 'etaf-web-cache)
(require 'etaf-web-router)
(require 'etaf-web-views)

(defvar etaf-web-discourse--known-origins (make-hash-table :test #'equal)
  "Map from detected Discourse origin URL to basic site info plist.")

(defvar etaf-web-discourse--categories-cache (make-hash-table :test #'equal)
  "Map from Discourse origin URL to cached `(:categories LIST :by-id HASH)'.")

(defconst etaf-web-discourse--narrow-breakpoint 84
  "Feed width below which Discourse topic rows fold metadata to line 2.")

(defconst etaf-web-discourse--wide-breakpoint 108
  "Viewport width at or above which the category navigation rail docks left.")

(defconst etaf-web-discourse--default-sidebar-cols 26
  "Default docked navigation rail width in character columns.")

(defconst etaf-web-discourse--min-sidebar-cols 20
  "Minimum docked navigation rail width in character columns.")

;;; ---------------------------------------------------------------------------
;;; URL parsing, detection & formatting helpers
;;; ---------------------------------------------------------------------------

(defun etaf-web-discourse--origin (url)
  "Return `scheme://host[:port]' origin string for HTTP(S) URL, or nil."
  (when (etaf-web--http-url-p url)
    (let* ((parsed (url-generic-parse-url url))
           (scheme (downcase (or (url-type parsed) "")))
           (host (and (url-host parsed) (downcase (url-host parsed))))
           (port (url-port-if-non-default parsed)))
      (when (and (member scheme '("http" "https")) host (not (string-empty-p host)))
        (format "%s://%s%s" scheme host (if port (format ":%d" port) ""))))))

(defun etaf-web-discourse--parse-route (url)
  "Classify Discourse URL into a route plist, or nil when unsupported."
  (when-let* ((origin (etaf-web-discourse--origin url)))
    (let* ((parsed (url-generic-parse-url url))
           (raw-path (or (url-filename parsed) "/"))
           (qpos (string-match "\\?" raw-path))
           (path (if qpos (substring raw-path 0 qpos) raw-path))
           (query (if qpos (substring raw-path (1+ qpos)) ""))
           (clean (if (and (> (length path) 1) (string-suffix-p "/" path))
                      (substring path 0 -1)
                    path)))
      (cond
       ((or (string-empty-p clean) (equal clean "/") (equal clean "/latest"))
        (list :kind 'list :tab 'latest :origin origin))
       ((string-prefix-p "/top" clean)
        (list :kind 'list :tab 'top :origin origin))
       ((equal clean "/categories")
        (list :kind 'list :tab 'categories :origin origin))
       ((string-match "\\`/c/\\(.+\\)/\\([0-9]+\\)\\'" clean)
        (list :kind 'list :tab 'latest :origin origin
              :category-path (match-string 1 clean)
              :category-id (string-to-number (match-string 2 clean))))
       ((string-match "\\`/t/\\(?:[^/]+/\\)?\\([0-9]+\\)\\(?:/[0-9]+\\)?\\'" clean)
        (list :kind 'thread :origin origin
              :topic-id (string-to-number (match-string 1 clean))))
       ((equal clean "/search")
        (let* ((params (url-parse-query-string query))
               (q (car (cdr (assoc "q" params)))))
          (list :kind 'list :tab 'latest :origin origin
                :search (or q ""))))
       (t nil)))))

(defun etaf-web-discourse--match-url-p (url)
  "Return non-nil when URL belongs to a known Discourse origin and route."
  (when-let* ((origin (etaf-web-discourse--origin url)))
    (and (gethash origin etaf-web-discourse--known-origins)
         (etaf-web-discourse--parse-route url)
         t)))

(defun etaf-web-discourse--dom-title (dom origin)
  "Extract page title from DOM, falling back to ORIGIN's host."
  (let ((tn (and dom (etaf-web--find-first dom (lambda (n) (eq (dom-tag n) 'title))))))
    (or (and tn (etaf-web--clean-text tn))
        (car (etaf-web--url-parts origin)))))

(defun etaf-web-discourse--match-html-p (url _headers html dom)
  "Return non-nil when HTML/DOM belongs to a Discourse forum on a valid route."
  (when-let* ((origin (etaf-web-discourse--origin url)))
    (when (etaf-web-discourse--parse-route url)
      (let* ((gens (etaf-web--meta-generators dom))
             (gen-hit (cl-some (lambda (g) (string-prefix-p "discourse" (downcase g))) gens))
             (meta-hit (or gen-hit
                           (and (stringp html)
                                (string-match-p
                                 "name=[\"']discourse_theme_id[\"']\\|content=[\"']Discourse "
                                 html)))))
        (when meta-hit
          (let ((title (etaf-web-discourse--dom-title dom origin))
                (desc (and dom (etaf-web--meta-content dom 'name '("description")))))
            (puthash origin (list :title title :description desc)
                     etaf-web-discourse--known-origins))
          t)))))

(defun etaf-web-discourse--compact-count (n)
  "Format integer N compactly (e.g. 1240 -> \"1.2k\")."
  (let ((num (if (numberp n) n 0)))
    (cond
     ((>= num 10000) (format "%dk" (/ num 1000)))
     ((>= num 1000) (format "%.1fk" (/ (float num) 1000.0)))
     (t (format "%d" num)))))

(defun etaf-web-discourse--relative-time (iso)
  "Format ISO 8601 timestamp string ISO as concise Chinese relative time."
  (if (not (and (stringp iso) (not (string-empty-p iso))))
      ""
    (let ((parsed (ignore-errors (parse-iso8601-time-string iso))))
      (if (not parsed)
          (if (>= (length iso) 10) (substring iso 0 10) iso)
        (let ((delta (max 0 (- (float-time) (float-time parsed)))))
          (cond
           ((< delta 60) "刚刚")
           ((< delta 3600) (format "%d 分钟前" (floor (/ delta 60))))
           ((< delta 86400) (format "%d 小时前" (floor (/ delta 3600))))
           ((< delta 172800) "昨天")
           ((< delta (* 30 86400)) (format "%d 天前" (floor (/ delta 86400))))
           (t (format-time-string "%Y-%m-%d" parsed))))))))

(defun etaf-web-discourse--format-datetime (iso)
  "Format ISO 8601 timestamp ISO as `YYYY-MM-DD HH:MM'."
  (if (not (and (stringp iso) (not (string-empty-p iso))))
      ""
    (let ((parsed (ignore-errors (parse-iso8601-time-string iso))))
      (if parsed
          (format-time-string "%Y-%m-%d %H:%M" parsed)
        (if (>= (length iso) 16)
            (replace-regexp-in-string "T" " " (substring iso 0 16))
          iso)))))

(defun etaf-web-discourse--strip-front-matter (markdown)
  "Remove leading YAML front matter block from MARKDOWN."
  (let ((text (or markdown "")))
    (if (string-match "\\`---\n\\(?:.\\|\n\\)*?\n---\n+" text)
        (substring text (match-end 0))
      text)))

(defun etaf-web-discourse--post-likes (post)
  "Extract like count from Discourse POST alist."
  (let ((summary (alist-get 'actions_summary post))
        (count 0))
    (when (vectorp summary)
      (cl-loop for item across summary
               when (eql (alist-get 'id item) 2)
               do (setq count (or (alist-get 'count item) 0))))
    count))

(defun etaf-web-discourse--category-dot-token (cat-id)
  "Return a subtle theme-derived dot color token for category CAT-ID."
  (pcase (mod (abs (or cat-id 0)) 6)
    (0 (etaf-theme-token :ui-accent "#0969da"))
    (1 (etaf-theme-token :ui-success-fg "#2da44e"))
    (2 (etaf-theme-token :ui-warning-fg "#bf8700"))
    (3 (etaf-theme-token :web-dot-purple "#8250df"))
    (4 (etaf-theme-token :web-dot-teal "#1b7c83"))
    (_ (etaf-theme-token :ui-danger-fg "#cf222e"))))

(defun etaf-web-discourse--clean-cooked (html)
  "Strip Discourse lightbox `.meta' dimension overlays from cooked HTML."
  (replace-regexp-in-string
   "<div class=\"meta\"[^>]*>\\(?:.\\|\n\\)*?</div>"
   ""
   (or html "")))

(defun etaf-web-discourse--border (key fallback &optional px)
  "Build a solid Theme border token of PX pixels for KEY."
  (let ((w (or px 1)))
    (etaf-theme-token key fallback (lambda (c) (list (list 'px w) 'solid c)))))

;;; ---------------------------------------------------------------------------
;;; Async JSON fetching
;;; ---------------------------------------------------------------------------

(defun etaf-web-discourse--fetch-json-async (url callback)
  "Fetch JSON from URL asynchronously; invoke CALLBACK with `(DATA ERR)'."
  (etaf-web--fetch-raw-async
   url
   (lambda (resp err)
     (if err
         (funcall callback nil err)
       (let ((parsed nil)
             (parse-err nil))
         (condition-case perr
             (let* ((raw (decode-coding-string (or (plist-get resp :body-bytes) "") 'utf-8))
                    (trimmed (string-trim raw)))
               (setq parsed (json-parse-string trimmed :object-type 'alist :array-type 'array)))
           (error
            (setq parse-err
                  (list :kind 'parse
                        :message (format "无法解析 Discourse JSON (%s): %s"
                                         url (error-message-string perr))))))
         (if parse-err
             (funcall callback nil parse-err)
           (funcall callback parsed nil)))))
   (etaf-web--effective-timeout)))

(defun etaf-web-discourse--ensure-categories (origin callback)
  "Fetch and cache categories for ORIGIN, invoking CALLBACK with cache plist."
  (if-let* ((cached (gethash origin etaf-web-discourse--categories-cache)))
      (progn
        (funcall callback cached)
        (lambda () nil))
    (etaf-web-discourse--fetch-json-async
     (concat origin "/categories.json")
     (lambda (data _err)
       (let* ((clist (and data (alist-get 'categories (alist-get 'category_list data))))
              (cats (if (vectorp clist) (append clist nil) nil))
              (by-id (make-hash-table :test #'eql)))
         (dolist (cat cats)
           (when-let* ((cid (alist-get 'id cat)))
             (puthash cid cat by-id)))
         (let ((entry (list :categories cats :by-id by-id)))
           (when cats
             (puthash origin entry etaf-web-discourse--categories-cache))
           (funcall callback entry)))))))

;;; ---------------------------------------------------------------------------
;;; Data normalization (List & Thread)
;;; ---------------------------------------------------------------------------

(defun etaf-web-discourse--users-table (data)
  "Build user-id -> username hash table from Discourse JSON DATA."
  (let ((tbl (make-hash-table :test #'eql))
        (users (alist-get 'users data)))
    (when (vectorp users)
      (cl-loop for u across users
               for uid = (alist-get 'id u)
               for uname = (alist-get 'username u)
               when (and uid uname)
               do (puthash uid uname tbl)))
    tbl))

(defun etaf-web-discourse--normalize-tags (raw-tags)
  "Normalize Discourse RAW-TAGS (strings or tag alists) into a string list."
  (when (vectorp raw-tags)
    (delq nil
          (cl-loop for tg across raw-tags
                   collect (cond
                            ((stringp tg) tg)
                            ((listp tg)
                             (or (alist-get 'name tg)
                                 (alist-get 'slug tg)))
                            (t nil))))))

(defun etaf-web-discourse--normalize-topic (topic users-tbl by-id origin)
  "Normalize Discourse TOPIC alist into a clean plist for rendering."
  (let* ((id (alist-get 'id topic))
         (slug (or (alist-get 'slug topic) "topic"))
         (title (or (alist-get 'title topic) (alist-get 'fancy_title topic) "未命名话题"))
         (cat-id (alist-get 'category_id topic))
         (cat (and by-id cat-id (gethash cat-id by-id)))
         (cat-name (and cat (alist-get 'name cat)))
         (posts-count (or (alist-get 'posts_count topic) 1))
         (replies (max 0 (1- posts-count)))
         (views (or (alist-get 'views topic) 0))
         (posters (alist-get 'posters topic))
         (first-poster (and (vectorp posters) (> (length posters) 0)
                            (aref posters 0)))
         (op-id (and first-poster (alist-get 'user_id first-poster)))
         (author (or (and op-id (gethash op-id users-tbl))
                     (alist-get 'last_poster_username topic)
                     ""))
         (last-poster (or (alist-get 'last_poster_username topic) ""))
         (tags (etaf-web-discourse--normalize-tags (alist-get 'tags topic)))
         (activity (or (alist-get 'last_posted_at topic)
                       (alist-get 'bumped_at topic)
                       (alist-get 'created_at topic)
                       "")))
    (list :id id
          :slug slug
          :url (format "%s/t/%s/%d" origin slug id)
          :title title
          :category-id cat-id
          :category-name cat-name
          :replies replies
          :views views
          :author author
          :last-poster last-poster
          :tags tags
          :activity (etaf-web-discourse--relative-time activity))))

(defun etaf-web-discourse--parse-list-payload (data origin by-id)
  "Extract `(:topics LIST :more-url STRING-OR-NIL)' from list/search JSON DATA."
  (let ((users-tbl (etaf-web-discourse--users-table data))
        (tl (alist-get 'topic_list data)))
    (if tl
        (let* ((raw-topics (alist-get 'topics tl))
               (topics (when (vectorp raw-topics)
                         (cl-loop for tp across raw-topics
                                  collect (etaf-web-discourse--normalize-topic
                                           tp users-tbl by-id origin))))
               (more (alist-get 'more_topics_url tl)))
          (list :topics topics
                :more-url (and (stringp more) (not (string-empty-p more)) more)))
      ;; `/search.json' payload carries top-level `topics' and `posts'.
      (let* ((raw-topics (alist-get 'topics data))
             (topics (when (vectorp raw-topics)
                       (cl-loop for tp across raw-topics
                                collect (etaf-web-discourse--normalize-topic
                                         tp users-tbl by-id origin)))))
        (list :topics topics :more-url nil)))))

(defun etaf-web-discourse--endpoint-for-list (origin tab cat-id cat-path query page)
  "Build Discourse JSON endpoint URL for list parameters."
  (cond
   ((and (stringp query) (not (string-blank-p query)))
    (format "%s/search.json?q=%s" origin (url-hexify-string (string-trim query))))
   (cat-id
    (let ((base (if (and (stringp cat-path) (not (string-empty-p cat-path)))
                    (format "%s/c/%s/%d.json" origin cat-path cat-id)
                  (format "%s/c/%d.json" origin cat-id))))
      (if (> page 0) (format "%s?page=%d" base page) base)))
   ((eq tab 'top)
    (if (> page 0) (format "%s/top.json?page=%d" origin page)
      (concat origin "/top.json")))
   ((eq tab 'unanswered)
    (format "%s/latest.json?max_posts=1%s"
            origin (if (> page 0) (format "&page=%d" page) "")))
   (t
    (if (> page 0) (format "%s/latest.json?page=%d" origin page)
      (concat origin "/latest.json")))))

(defun etaf-web-discourse--more-json-url (origin more-url)
  "Convert Discourse `more_topics_url' like `/latest?page=1' to `.json' URL."
  (when (and (stringp more-url) (not (string-empty-p more-url)))
    (let* ((abs (if (string-prefix-p "http" more-url)
                    more-url
                  (concat origin (if (string-prefix-p "/" more-url) "" "/") more-url)))
           (qpos (string-match "\\?" abs)))
      (if qpos
          (let ((base (substring abs 0 qpos))
                (qs (substring abs qpos)))
            (if (string-suffix-p ".json" base)
                abs
              (concat base ".json" qs)))
        (if (string-suffix-p ".json" abs) abs (concat abs ".json"))))))


(defun etaf-web-discourse--compile-post-entry (post origin &optional rewriter)
  "Convert Discourse POST alist into a render-ready plist with parsed Markdown.
Uses fragment mode so embedded `<aside class=\"onebox\">' or `<aside
class=\"quote\">' cards never hijack main-content extraction, and records
remote image URLs for asynchronous background download."
  (let* ((pnum (or (alist-get 'post_number post) 1))
         (uname (or (alist-get 'username post) "anonymous"))
         (created (etaf-web-discourse--format-datetime (alist-get 'created_at post)))
         (likes (etaf-web-discourse--post-likes post))
         (replies (or (alist-get 'reply_count post) 0))
         (cooked (etaf-web-discourse--clean-cooked (alist-get 'cooked post)))
         (md-raw (condition-case _err
                     (plist-get (etaf-web--compile
                                 cooked :base-url origin
                                 :image-rewriter rewriter :fragment t)
                                :markdown)
                   (etaf-web-error "")))
         (body-md (string-trim (etaf-web-discourse--strip-front-matter md-raw)))
         (img-urls (etaf-web--remote-image-references body-md))
         (doc (etaf-web--parse-embedded-markdown
               (if (string-empty-p body-md) "（空楼层）" body-md))))
    (list :id (alist-get 'id post)
          :number pnum
          :username uname
          :created created
          :likes likes
          :replies replies
          :image-urls img-urls
          :doc doc)))


(provide 'etaf-web-adapter-discourse-data)
;;; etaf-web-adapter-discourse-data.el ends here
