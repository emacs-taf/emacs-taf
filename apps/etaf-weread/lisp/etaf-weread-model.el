;;; etaf-weread-model.el --- Reader session orchestration and actions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Session creation, section navigation, background list prefetching, book
;; detail/highlight loading, local SQLite highlight indexing, and public state
;; snapshots for `etaf-weread'.  Preferences, bounded caches, decoders and
;; layout fitting live in `etaf-weread-model-reading'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-weread-service)
(require 'etaf-weread-index)
(require 'etaf-weread-theme)
(require 'etaf-weread-model-reading)

;;; ---------------------------------------------------------------------------
;;; Construction
;;; ---------------------------------------------------------------------------

(cl-defun etaf-weread-create (&key client)
  "Create a reader session that talks to CLIENT."
  (let* ((client (or client
                     (if etaf-weread-client-factory
                         (funcall etaf-weread-client-factory)
                       (etaf-weread-make-client))))
         (settings (etaf-weread--settings-read)))
    (when (memq (plist-get settings :theme) '(dark light sepia))
      (etaf-set-app-theme 'etaf-weread (plist-get settings :theme))
      (etaf-set-value etaf-weread--theme-mode etaf-weread-theme))
    (list :client client
          :buffer nil
          :settings-file etaf-weread-settings-file
          :disposed nil
          :started-at nil
          :follow-timer nil
          :generation 0
          :detail-generation 0
          :notes-generation 0
          :list-key nil
          :list-cache (etaf-list-cache-create :grace 3)
          :detail-cache (etaf-weread--book-cache-create)
          :notes-cache (etaf-weread--book-cache-create)
          :section (etaf-ref :shelf :name 'etaf-weread-section)
          :filter (etaf-ref "all" :name 'etaf-weread-filter)
          :mode (etaf-ref 'browse :name 'etaf-weread-mode)
          :query (etaf-ref "" :name 'etaf-weread-query)
          :title (etaf-ref "全部书架" :name 'etaf-weread-title)
          :subtitle (etaf-ref "书架里的全部书" :name 'etaf-weread-subtitle)
          :rows (etaf-ref nil :name 'etaf-weread-rows)
          :list-total (etaf-ref 0 :name 'etaf-weread-list-total)
          :selection (etaf-ref 0 :name 'etaf-weread-selection)
          :window-start (etaf-ref 0 :name 'etaf-weread-window-start)
          :window-rows (etaf-ref 0 :name 'etaf-weread-window-rows)
          :page-size (etaf-ref etaf-weread-page-size :name 'etaf-weread-page-size)
          :pane (etaf-ref 'list :name 'etaf-weread-pane)
          :pane-scroll (etaf-ref 0 :name 'etaf-weread-pane-scroll)
          :pane-rows (etaf-ref 10 :name 'etaf-weread-pane-rows)
          :pane-total (etaf-ref 0 :name 'etaf-weread-pane-total)
          :detail (etaf-ref nil :name 'etaf-weread-detail)
          :notes (etaf-ref nil :name 'etaf-weread-notes)
          :stats (etaf-ref nil :name 'etaf-weread-stats)
          :index-query (etaf-ref "" :name 'etaf-weread-index-query)
          :index-syncing (etaf-ref nil :name 'etaf-weread-index-syncing)
          :index-controller nil
          :index-generation 0
          :index-pending nil
          :account (etaf-ref nil :name 'etaf-weread-account)
          :summary (etaf-ref "" :name 'etaf-weread-summary)
          :theme (etaf-ref (etaf-weread-theme-defaults) :name 'etaf-weread-theme)
          :layout (etaf-ref 'wide :name 'etaf-weread-layout)
          :loading (etaf-ref nil :name 'etaf-weread-loading)
          :error (etaf-ref nil :name 'etaf-weread-error)
          :message (etaf-ref nil :name 'etaf-weread-message))))

;;; ---------------------------------------------------------------------------
;;; Section labels and list loading
;;; ---------------------------------------------------------------------------

(defun etaf-weread--section-label (section)
  "Return the sidebar label of SECTION, or nil."
  (seq-some (lambda (group)
              (when-let* ((entry (assq section (cdr group))))
                (nth 1 entry)))
            etaf-weread-sections))

(defun etaf-weread-set-filter (app filter)
  "Show the shelf FILTER in APP and load its books."
  (let* ((filter (string-remove-prefix ":" (downcase (format "%s" filter))))
         (section (pcase filter
                    ((or "all" "shelf") :shelf)
                    ((or "reading" "in-progress") :reading)
                    ((or "finished" "done") :finished)
                    (_ (signal 'etaf-weread-error
                               (list (format "Unknown shelf filter: %S"
                                             filter)))))))
    (etaf-weread-locate app section)))

(defun etaf-weread--shelf-filter (section)
  "Return the backend filter string of shelf SECTION."
  (pcase section
    (:reading "reading")
    (:finished "finished")
    (_ "all")))

(defun etaf-weread-locate (app section)
  "Show SECTION of APP and load its rows."
  (unless (etaf-weread--section-label section)
    (signal 'etaf-weread-error (list (format "Unknown section: %S" section))))
  (let* ((key (etaf-weread--list-key app section))
         (same-p (equal key (plist-get app :list-key))))
    (etaf-batch
      (etaf-weread--write app :section section)
      (etaf-weread--write app :title
                          (or (etaf-weread--section-label section) "书架"))
      (etaf-weread--write
       app :subtitle
       (or (cdr (assq section etaf-weread--section-subtitles)) ""))
      (etaf-weread--write app :mode
                          (pcase section
                            (:search 'search)
                            (:index 'index)
                            (:stats 'stats)
                            (_ 'browse)))
      (etaf-weread--write app :filter (etaf-weread--shelf-filter section))
      (etaf-weread--write app :pane-scroll 0)
      (etaf-weread--show-list-pane app)
      (setf (plist-get app :list-key) key)
      (etaf-weread--show-cached-list app key same-p))
    (if (eq section :index)
        (etaf-weread--index-reload app)
      (cond ((eq section :search)
             (when (not (string-empty-p (etaf-weread--read app :query)))
               (etaf-weread--load-list
                app key (etaf-weread--list-request app section) same-p
                (and (etaf-weread--list-entry app key) t))))
            (t (etaf-weread--load-list
                app key (etaf-weread--list-request app section) same-p
                (and (etaf-weread--list-entry app key) t)))))))

(defun etaf-weread-cycle-theme (app)
  "Switch APP to the next appearance and return it."
  (let* ((order '(dark light sepia))
         (cur (let ((m (etaf-value etaf-weread--theme-mode)))
                (if (eq m 'auto) (etaf-appearance) m)))
         (mode (or (cadr (memq cur order)) 'dark)))
    (etaf-set-app-theme 'etaf-weread mode)
    (etaf-set-value etaf-weread--theme-mode mode)
    (etaf-weread--write app :theme (etaf-weread-theme-defaults mode))
    (etaf-weread--settings-write app)
    (etaf-weread--note app (format "外观：%s"
                                   (pcase mode
                                     ('dark "深色")
                                     ('light "浅色")
                                     (_ "纸色"))))
    mode))

(defun etaf-weread-search (app keyword)
  "Search the WeChat Reading store for KEYWORD and show the matches."
  (let ((keyword (string-trim (or keyword ""))))
    (when (string-empty-p keyword)
      (signal 'etaf-weread-error '("搜索关键词不能为空")))
    (let* ((key (list :search keyword))
           (same-p (equal key (plist-get app :list-key))))
      (etaf-batch
        (etaf-weread--write app :section :search)
        (etaf-weread--write app :mode 'search)
        (etaf-weread--write app :query keyword)
        (etaf-weread--write app :title "搜索结果")
        (etaf-weread--write app :subtitle (format "关键词：%s" keyword))
        (etaf-weread--write app :pane-scroll 0)
        (etaf-weread--show-list-pane app)
        (setf (plist-get app :list-key) key)
        (etaf-weread--show-cached-list app key same-p))
      (etaf-weread--load-list app key (etaf-weread--list-request app :search)
                              same-p (and (etaf-weread--list-entry app key) t)))))

(defun etaf-weread--list-key (app section)
  "Return the cache key of SECTION in APP."
  (pcase section
    (:index (list :index))
    (:search (list :search (etaf-weread--read app :query)))
    (_ (list section))))

(defun etaf-weread--list-request (app section)
  "Return the backend request for SECTION in APP."
  (pcase section
    (:notebook (list :op :notebook :limit etaf-weread-list-limit))
    (:search (list :op :search :keyword (etaf-weread--read app :query)
                   :count etaf-weread-search-count))
    (:stats (list :op :stats))
    (:index nil)
    (_ (list :op :shelf :filter (etaf-weread--shelf-filter section)
             :limit etaf-weread-list-limit))))

(defconst etaf-weread--cached-sections
  '(:shelf :reading :finished :notebook :stats)
  "Sections whose lists live in the session's list cache.")

(defun etaf-weread--cache-candidate (app now)
  "Return the (SECTION KEY REQUEST) to refresh in the background, or nil."
  (when (and etaf-weread-prefetch-lists
             (not (plist-get app :disposed))
             (etaf-weread--cache-visible-p app)
             (not (etaf-weread--read app :loading)))
    (let* ((pairs (cl-loop for section in etaf-weread--cached-sections
                           collect (cons (etaf-weread--list-key app section)
                                         section)))
           (key (etaf-list-cache-next (plist-get app :list-cache)
                                      (mapcar #'car pairs)
                                      now etaf-weread-library-refresh-interval)))
      (when key
        (let ((section (cdr (assq key pairs))))
          (list section key (etaf-weread--list-request app section)))))))

(defun etaf-weread--cache-visible-p (app)
  "Return non-nil when APP's buffer can be seen, or the session is headless."
  (let ((buffer (plist-get app :buffer)))
    (or (null buffer)
        (and (buffer-live-p buffer)
             (get-buffer-window buffer t)))))

(defun etaf-weread--prefetch-list (app)
  "Refresh one cached list of APP in the background when one is due."
  (when-let* ((candidate (etaf-weread--cache-candidate app (float-time))))
    (etaf-weread--load-list app (nth 1 candidate) (nth 2 candidate) t t)))

(defun etaf-weread--schedule-prefetch (app)
  "Arm APP's idle cache refresh, replacing any timer already armed."
  (when etaf-weread-prefetch-lists
    (etaf-list-cache-arm (plist-get app :list-cache)
                         (lambda ()
                           (unless (plist-get app :disposed)
                             (etaf-weread--prefetch-list app)))
                         :interval etaf-weread-prefetch-interval)))

(defun etaf-weread--list-entry (app key)
  "Return APP's cached list for KEY, or nil."
  (etaf-list-cache-entry (plist-get app :list-cache) key))

(defun etaf-weread--show-cached-list (app key keep-position-p)
  "Show APP's cached rows for KEY when one exists, without a loading state."
  (let ((entry (etaf-weread--list-entry app key)))
    (etaf-batch
      (etaf-weread--write app :rows (plist-get entry :rows))
      (etaf-weread--write app :list-total (or (plist-get entry :total) 0))
      (if keep-position-p
          (etaf-weread--clamp-list-position app)
        (etaf-weread--write app :selection 0)
        (etaf-weread--write app :window-start 0))
      (etaf-weread--write app :loading nil))))

(defun etaf-weread--load-list
    (app key request &optional keep-position-p background)
  "Load REQUEST for APP, caching its rows under KEY."
  (let* ((generation
          (if background
              (plist-get app :generation)
            (setf (plist-get app :generation)
                  (1+ (plist-get app :generation)))))
         (cache (plist-get app :list-cache))
         (previous (etaf-list-cache-entry cache key)))
    (when background
      (etaf-list-cache-set-busy cache t))
    (unless background
      (etaf-weread--write app :loading t)
      (etaf-weread--write app :error nil))
    (etaf-weread--call
     app request
     :on-ok
     (lambda (data)
       (when background
         (etaf-list-cache-set-busy cache nil))
       (etaf-list-cache-note-success cache)
       (let* ((rows (etaf-weread--rows-for app request data))
              (total (or (etaf-weread--parse-number (plist-get data :total))
                         (length rows)))
              (unchanged (and previous
                              (equal (plist-get previous :rows) rows)
                              (equal (plist-get previous :total) total))))
         (etaf-list-cache-put cache key rows total)
         (when (and (= generation (plist-get app :generation))
                    (equal key (plist-get app :list-key)))
           (if unchanged
               (etaf-weread--write app :loading nil)
             (let ((summary (etaf-weread--list-summary app request data rows)))
               (etaf-batch
                 (etaf-weread--write app :rows rows)
                 (etaf-weread--write app :list-total total)
                 (if keep-position-p
                     (etaf-weread--clamp-list-position app)
                   (etaf-weread--write app :selection 0)
                   (etaf-weread--write app :window-start 0))
                 (etaf-weread--write app :loading nil)
                 (etaf-weread--write app :summary summary)
                 (etaf-weread--note app summary)))
             (etaf-weread--sync-pane-total app)
             (when (etaf-weread--pane-shown-p app)
               (etaf-weread--schedule-detail
                app (etaf-weread--selected-id app)))))))
     :on-error
     (lambda (message _hint code)
       (etaf-list-cache-note-failure cache code)
       (when background
         (etaf-list-cache-set-busy cache nil))
       (when (and (= generation (plist-get app :generation))
                  (equal key (plist-get app :list-key))
                  (not background))
         (etaf-weread--write app :loading nil)
         (etaf-weread--write app :rows nil)
         (etaf-weread--write app :list-total 0)
         (etaf-weread--write app :summary "")
         (etaf-weread--note app message))))))

(defun etaf-weread--rows-for (app request data)
  "Map backend DATA of REQUEST into APP's book rows."
  (let ((payload (etaf-weread--payload data)))
    (pcase (plist-get request :op)
      (:shelf (etaf-weread--book-rows (plist-get payload :shelf) :shelf))
      (:notebook (etaf-weread--book-rows (plist-get payload :books) :notebook))
      (:search (etaf-weread--book-rows (plist-get payload :books) :search))
      (:stats
       (etaf-weread--write app :stats (etaf-weread--stats-from-data data))
       (etaf-weread--book-rows (plist-get payload :top) :stats))
      (_ nil))))

(defun etaf-weread--list-summary (app request data rows)
  "Return the status-line summary of DATA loaded for REQUEST in APP."
  (pcase (plist-get request :op)
    (:shelf (format "书架 %s 本 · 在读 %s · 读完 %s"
                    (or (etaf-weread--parse-number (plist-get data :books))
                        (length rows))
                    (or (etaf-weread--parse-number (plist-get data :reading)) 0)
                    (or (etaf-weread--parse-number (plist-get data :finished))
                        0)))
    (:notebook (format "有笔记 %s 本 · 笔记 %s · 想法 %s"
                       (or (etaf-weread--parse-number (plist-get data :books))
                           (length rows))
                       (or (etaf-weread--parse-number (plist-get data :notes))
                           0)
                       (or (etaf-weread--parse-number (plist-get data :reviews))
                           0)))
    (:search (format "搜索「%s」· 展示了 %d 本"
                     (etaf-weread--read app :query) (length rows)))
    (:stats (let ((stats (etaf-weread--read app :stats)))
              (or (plist-get stats :conclusion)
                  (format "读得最多的 %d 本" (length rows)))))
    (_ "")))

;;; ---------------------------------------------------------------------------
;;; Book detail and highlights
;;; ---------------------------------------------------------------------------

(defun etaf-weread-show-book (app item &optional pane)
  "Show the book ITEM in APP's side pane and load what is missing."
  (let ((id (etaf-weread--item-id item)))
    (unless id
      (signal 'etaf-weread-error '("No book selected")))
    (let ((pane (or pane 'detail)))
      (unless (memq pane '(detail notes))
        (signal 'etaf-weread-error (list (format "Unknown pane: %S" pane))))
      (etaf-weread--write app :pane pane)
      (etaf-weread--write app :pane-scroll 0)
      (etaf-weread--publish-detail app id (etaf-weread--item-title item))
      (when (eq pane 'notes)
        (etaf-weread--publish-notes app id))
      (unless (etaf-weread--book-cache-get app :detail-cache id)
        (etaf-weread--load-detail app id))
      (when (and (eq pane 'notes)
                 (not (etaf-weread--book-cache-get app :notes-cache id)))
        (etaf-weread--load-notes app id)))
    id))

(defun etaf-weread--schedule-detail (app id)
  "Make APP's detail pane follow ID after a short quiet period."
  (when-let* ((timer (plist-get app :follow-timer)))
    (cancel-timer timer)
    (setf (plist-get app :follow-timer) nil))
  (when (and id (not (plist-get app :disposed)))
    (if (etaf-weread--book-cache-get app :detail-cache id)
        (etaf-weread--publish-detail app id)
      (etaf-weread--publish-detail app id nil)
      (setf (plist-get app :follow-timer)
            (run-at-time
             etaf-weread-detail-follow-delay nil
             (lambda ()
               (setf (plist-get app :follow-timer) nil)
               (when (and (not (plist-get app :disposed))
                          (equal id (etaf-weread--selected-id app))
                          (not (etaf-weread--book-cache-get
                                app :detail-cache id)))
                 (etaf-weread--load-detail app id))))))))

(defun etaf-weread--publish-detail (app id &optional title)
  "Publish APP's detail data for ID, using cached data when available."
  (let ((detail (or (etaf-weread--book-cache-get app :detail-cache id)
                    (list :id id :title (or title "") :loading t))))
    (etaf-weread--write app :detail detail)
    (etaf-weread--sync-pane-total app)))

(defun etaf-weread--publish-notes (app id)
  "Publish APP's highlights for ID, using cached data when available."
  (let ((notes (or (etaf-weread--book-cache-get app :notes-cache id)
                   (list :id id :loading t))))
    (etaf-weread--write app :notes notes)
    (etaf-weread--sync-pane-total app)))

(defun etaf-weread--load-detail (app id)
  "Load book info, chapter list and counts of ID into APP."
  (let ((generation (cl-incf (plist-get app :detail-generation))))
    (etaf-weread--call
     app (list :op :book :id id)
     :on-ok
     (lambda (data)
       (let ((detail (etaf-weread--detail-from-data data id)))
         (etaf-weread--book-cache-put app :detail-cache id detail)
         (when (and (= generation (plist-get app :detail-generation))
                    (equal id (etaf-weread--detail-id app)))
           (etaf-weread--write app :detail detail)
           (etaf-weread--sync-pane-total app)
           (etaf-weread--note
            app (format "%s · %d 章 · %s"
                        (or (plist-get detail :title) id)
                        (length (plist-get detail :chapters))
                        (if (plist-get detail :progress)
                            (etaf-weread--progress-text
                             (plist-get detail :progress))
                          "未开始"))))))
     :on-error
     (lambda (message _hint _code)
       (when (and (= generation (plist-get app :detail-generation))
                  (equal id (etaf-weread--detail-id app)))
         (etaf-weread--write app :detail (list :id id :error message))
         (etaf-weread--note app message))))))

(defun etaf-weread--load-notes (app id)
  "Load the highlights and thoughts of book ID into APP."
  (let ((generation (cl-incf (plist-get app :notes-generation))))
    (etaf-weread--call
     app (list :op :notes :id id)
     :on-ok
     (lambda (data)
       (let ((notes (etaf-weread--notes-from-data data id)))
         (etaf-weread--book-cache-put app :notes-cache id notes)
         (when etaf-weread-index-on-read
           (condition-case error
               (etaf-weread--index-store app id notes)
             (error
              (etaf-weread--note
               app (format "索引写入失败：%s" (error-message-string error))))))
         (when (and (= generation (plist-get app :notes-generation))
                    (equal id (etaf-weread--detail-id app)))
           (etaf-weread--write app :notes notes)
           (etaf-weread--sync-pane-total app)
           (etaf-weread--note app (format "「%s」划线与想法：%d 条"
                                          (or (plist-get notes :title) id)
                                          (or (plist-get notes :count) 0))))))
     :on-error
     (lambda (message _hint _code)
       (when (and (= generation (plist-get app :notes-generation))
                  (equal id (etaf-weread--detail-id app)))
         (etaf-weread--write app :notes (list :id id :error message))
         (etaf-weread--note app message))))))

;;; ---------------------------------------------------------------------------
;;; Selection, panes and actions
;;; ---------------------------------------------------------------------------

(defun etaf-weread-move-selection (app delta)
  "Move APP's list selection by DELTA rows and keep it inside the page."
  (let* ((rows (etaf-weread--read app :rows))
         (total (length rows))
         (size (max 1 (etaf-weread--read app :page-size))))
    (when (> total 0)
      (let ((previous (etaf-weread--read app :selection))
            (selection (max 0 (min (1- total)
                                   (+ (etaf-weread--read app :selection)
                                      delta))))
            (start (etaf-weread--read app :window-start)))
        (cond ((< selection start) (setq start selection))
              ((>= selection (+ start size))
               (setq start (- (1+ selection) size))))
        (etaf-weread--write app :selection selection)
        (etaf-weread--write app :window-start (max 0 start))
        (when (and (/= selection previous)
                   (etaf-weread--pane-shown-p app))
          (etaf-weread--schedule-detail app (etaf-weread--selected-id app)))))))

(defun etaf-weread-activate-selection (app)
  "Open the book APP's selection points at."
  (when-let* ((row (etaf-weread--selected-row app)))
    (if (eq (plist-get row :kind) :highlight)
        (etaf-weread-show-book app (plist-get row :book) 'notes)
      (let ((pane (if (eq (plist-get (etaf-weread-state app) :section)
                          :notebook)
                      'notes
                    'detail)))
        (etaf-weread-show-book app row pane)))))

(defun etaf-weread-press-row (app index)
  "Press list row INDEX (counting from 1) in APP."
  (let ((total (length (etaf-weread--read app :rows))))
    (unless (and (integerp index) (>= index 1) (<= index total))
      (signal 'etaf-weread-error (list (format "No row %S" index))))
    (if (= (1- index) (etaf-weread--read app :selection))
        (etaf-weread-activate-selection app)
      (etaf-weread--write app :selection (1- index))
      (etaf-weread--clamp-list-position app)
      (when (etaf-weread--pane-shown-p app)
        (etaf-weread--schedule-detail app (etaf-weread--selected-id app))))))

(defun etaf-weread-show-pane (app pane)
  "Show PANE in APP and return it."
  (unless (memq pane '(detail notes))
    (signal 'etaf-weread-error (list (format "Unknown pane: %S" pane))))
  (etaf-weread--write app :pane pane)
  (etaf-weread--write app :pane-scroll 0)
  (when-let* (((eq pane 'notes))
              (detail-id (etaf-weread--detail-id app))
              ((not (etaf-weread--book-cache-get app :notes-cache detail-id))))
    (etaf-weread--load-notes app detail-id))
  pane)

(defun etaf-weread-toggle-pane (app)
  "Switch APP's side pane between the book detail and its highlights."
  (etaf-weread-show-pane app
                         (if (eq (etaf-weread--effective-pane app) 'detail)
                             'notes
                           'detail)))

(defun etaf-weread-scroll-pane (app delta)
  "Scroll APP's detail or highlight pane by DELTA rows."
  (let* ((total (etaf-weread--read app :pane-total))
         (size (max 1 (etaf-weread--read app :pane-rows))))
    (etaf-weread--write
     app :pane-scroll
     (max 0 (min (+ (etaf-weread--read app :pane-scroll) delta)
                 (max 0 (- total size)))))))

(defun etaf-weread-open-book (app &optional item)
  "Open ITEM, or APP's selected book, in the WeChat Reading web reader."
  (let* ((item (or item (etaf-weread--selected-row app)))
         (url (etaf-weread-reader-url item)))
    (unless url
      (signal 'etaf-weread-error '("No book to open")))
    (etaf-weread--note app (format "在浏览器中打开：%s"
                                   (or (etaf-weread--item-title item) url)))
    (browse-url url)
    url))

(defun etaf-weread-export-notes (app &optional item)
  "Export highlights and thoughts of ITEM or selected book as Markdown."
  (let* ((item (or item (etaf-weread--selected-row app)))
         (id (etaf-weread--item-id item)))
    (unless id
      (signal 'etaf-weread-error '("No book to export")))
    (etaf-weread--note app (format "正在导出笔记：%s…"
                                   (or (etaf-weread--item-title item) id)))
    (etaf-weread--call
     app (list :op :export :id id)
     :on-ok (lambda (data)
              (etaf-weread--note
               app (or (etaf-weread--string (plist-get data :conclusion))
                       (format "笔记已导出：%s" id)))))
    id))

(defun etaf-weread-refresh (app)
  "Reload APP's current list, account and statistics."
  (etaf-weread--write app :error nil)
  (etaf-weread--sync-layout app)
  (let* ((section (etaf-weread--read app :section))
         (key (etaf-weread--list-key app section)))
    (setf (plist-get app :list-key) key)
    (etaf-weread--load-list app key (etaf-weread--list-request app section) t)
    (when (eq section :search)
      (etaf-weread--write app :query (etaf-weread--read app :query))))
  (etaf-weread--request-account app)
  (unless (eq (etaf-weread--read app :section) :stats)
    (etaf-weread--request-stats app))
  (when (eq (etaf-weread--read app :section) :stats)
    (etaf-weread--request-stats app))
  (when (eq (etaf-weread--read app :section) :index)
    (etaf-weread--index-reload app))
  (etaf-weread--sync-pane-total app))

(defun etaf-weread--request-account (app)
  "Load APP's account from the stored login."
  (etaf-weread--call
   app (list :op :status)
   :on-ok (lambda (data)
            (etaf-weread--write
             app :account
             (list :name (or (etaf-weread--string (plist-get data :name))
                             "已登录")
                   :vid (etaf-weread--string (plist-get data :vid))
                   :login (etaf-weread--string (plist-get data :login))))
            (etaf-weread--write app :summary
                                (or (etaf-weread--read app :summary) "")))))

(defun etaf-weread--request-stats (app)
  "Load APP's aggregate reading statistics into the summary."
  (etaf-weread--call
   app (list :op :stats)
   :on-ok (lambda (data)
            (etaf-weread--write app :stats (etaf-weread--stats-from-data data))
            (unless (plist-get (etaf-weread--read app :stats) :error)
              (when (or (null (etaf-weread--read app :rows))
                        (eq (etaf-weread--read app :section) :stats))
                (etaf-weread--write
                 app :summary
                 (etaf-weread--string (plist-get data :conclusion))))))))

;;; ---------------------------------------------------------------------------
;;; Local highlight index
;;; ---------------------------------------------------------------------------

(defun etaf-weread--index-reload (app)
  "Show APP's local highlight index filtered by its `:index-query'."
  (condition-case error
      (let* ((stored (etaf-weread--index-rows app))
             (query (etaf-weread--read app :index-query))
             (rows (etaf-weread--index-list-rows
                    (etaf-weread--index-sorted
                     (etaf-weread--index-filter stored query)))))
        (etaf-batch
          (etaf-weread--write app :rows rows)
          (etaf-weread--write app :list-total (length rows))
          (etaf-weread--clamp-list-position app)
          (etaf-weread--write app :loading nil)
          (etaf-weread--write
           app :summary
           (format "本地索引 %d 条%s"
                   (length rows)
                   (if (string-empty-p (string-trim query))
                       ""
                     (format "（筛选：%s）" (string-trim query)))))
          (etaf-weread--note
           app (if (and (string-empty-p (string-trim query)) (null rows))
                   "本地索引还是空的：按 I 索引笔记本，或先翻几本书的笔记"
                 (format "本地索引 %d 条" (length rows)))))
        (length rows))
    (error
     (etaf-weread--write app :rows nil)
     (etaf-weread--write app :list-total 0)
     (etaf-weread--write app :loading nil)
     (etaf-weread--write app :error (error-message-string error))
     (etaf-weread--note
      app (format "本地索引不可用：%s" (error-message-string error)))
     0)))

(defun etaf-weread-index-search (app &optional keyword)
  "Filter APP's local highlight index by KEYWORD and show the results."
  (etaf-weread--write app :index-query (or keyword ""))
  (etaf-weread-locate app :index)
  (length (etaf-weread--read app :rows)))

(defun etaf-weread-index-notebook (app &optional refresh)
  "Index the highlights of every notebook book into APP's SQLite index."
  (let ((generation (cl-incf (plist-get app :index-generation))))
    (setf (plist-get app :index-pending) nil)
    (etaf-weread--write app :index-syncing "正在读取笔记本…")
    (etaf-weread--note app "正在读取笔记本…")
    (etaf-weread--call
     app (list :op :notebook :limit etaf-weread-list-limit)
     :on-ok
     (lambda (data)
       (when (= generation (plist-get app :index-generation))
         (let* ((payload (etaf-weread--payload data))
                (books (etaf-weread--book-rows
                        (plist-get payload :books) :notebook))
                (indexed (and (not refresh) (etaf-weread--index-books app)))
                (pending (cl-remove-if
                          (lambda (row)
                            (and indexed
                                 (gethash (plist-get row :id) indexed)))
                          books)))
           (setf (plist-get app :index-pending)
                 (list :generation generation :remaining pending
                       :total (length pending) :done 0 :stored 0))
           (if pending
               (progn
                 (etaf-weread--write app :index-syncing
                                     (format "索引 0/%d" (length pending)))
                 (etaf-weread--index-step app))
             (etaf-weread--write app :index-syncing nil)
             (etaf-weread--note app "索引已是最新")
             (when (eq (etaf-weread--read app :section) :index)
               (etaf-weread--index-reload app))))))
     :on-error
     (lambda (_message _hint _code)
       (when (= generation (plist-get app :index-generation))
         (etaf-weread--write app :index-syncing nil))))
    generation))

(defun etaf-weread--index-step (app)
  "Fetch the next pending notebook book and store its highlights."
  (let* ((pending (plist-get app :index-pending))
         (generation (and pending (plist-get pending :generation))))
    (when (and pending (= generation (plist-get app :index-generation)))
      (if (null (plist-get pending :remaining))
          (progn
            (setf (plist-get app :index-pending) nil)
            (etaf-weread--write app :index-syncing nil)
            (etaf-weread--note
             app (format "索引完成：写入 %d 条" (plist-get pending :stored)))
            (when (eq (etaf-weread--read app :section) :index)
              (etaf-weread--index-reload app)))
        (let* ((remaining (plist-get pending :remaining))
               (row (car remaining))
               (id (plist-get row :id))
               (title (or (plist-get row :title) id)))
          (etaf-weread--write
           app :index-syncing
           (format "索引 %d/%d：%s"
                   (1+ (plist-get pending :done))
                   (plist-get pending :total)
                   (truncate-string-to-width title 16 nil nil "…")))
          (etaf-weread--call
           app (list :op :notes :id id)
           :on-ok
           (lambda (data)
             (when (= generation (plist-get app :index-generation))
               (condition-case error
                   (let ((counts (etaf-weread--index-store
                                  app id
                                  (etaf-weread--notes-from-data data id))))
                     (plist-put pending :stored
                                (+ (plist-get pending :stored)
                                   (plist-get counts :stored))))
                 (error
                  (etaf-weread--note
                   app (format "索引写入失败：%s"
                               (error-message-string error)))))
               (plist-put pending :remaining (cdr remaining))
               (plist-put pending :done (1+ (plist-get pending :done)))
               (etaf-weread--index-step app)))
           :on-error
           (lambda (message _hint _code)
             (when (= generation (plist-get app :index-generation))
               (setf (plist-get app :index-pending) nil)
               (etaf-weread--write app :index-syncing nil)
               (etaf-weread--note
                app (format "索引中断：%s" message))))))))))

;;; ---------------------------------------------------------------------------
;;; Session lifecycle and detached state
;;; ---------------------------------------------------------------------------

(defun etaf-weread--start (app)
  "Start APP: fit the layout and warm the list cache."
  (setf (plist-get app :disposed) nil
        (plist-get app :started-at) (float-time))
  (etaf-weread--sync-layout app)
  (etaf-weread--schedule-prefetch app))

(defun etaf-weread--dispose (app)
  "Release APP's timers, local index and in-flight requests."
  (setf (plist-get app :disposed) t)
  (cl-incf (plist-get app :index-generation))
  (setf (plist-get app :index-pending) nil)
  (when-let* ((timer (plist-get app :follow-timer)))
    (cancel-timer timer)
    (setf (plist-get app :follow-timer) nil))
  (etaf-list-cache-disarm (plist-get app :list-cache))
  (etaf-weread--index-dispose app)
  (etaf-weread-cancel (etaf-weread--client app)))

(defun etaf-weread-state (app)
  "Return APP's session state as a detached plist."
  (let* ((rows (etaf-weread--read app :rows))
         (page (etaf-weread--page-rows app))
         (detail (etaf-weread--read app :detail))
         (notes (etaf-weread--read app :notes))
         (stats (etaf-weread--read app :stats)))
    (list :section (etaf-weread--read app :section)
          :filter (etaf-weread--read app :filter)
          :title (etaf-weread--read app :title)
          :subtitle (etaf-weread--read app :subtitle)
          :mode (etaf-weread--read app :mode)
          :query (etaf-weread--read app :query)
          :items (mapcar #'copy-sequence rows)
          :visible (mapcar #'copy-sequence (nth 0 page))
          :window-start (nth 1 page)
          :selection (etaf-weread--read app :selection)
          :page-size (etaf-weread--read app :page-size)
          :viewport-width
          (let ((runtime (and (buffer-live-p (plist-get app :buffer))
                              (etaf-runtime-for-buffer
                               (plist-get app :buffer)))))
            (and runtime (etaf-runtime-mounted-p runtime)
                 (car (etaf-runtime-viewport runtime))))
          :rows-total (length rows)
          :list-total (etaf-weread--read app :list-total)
          :layout (etaf-weread--read app :layout)
          :pane (etaf-weread--read app :pane)
          :pane-rows (etaf-weread--read app :pane-rows)
          :pane-scroll (etaf-weread--read app :pane-scroll)
          :pane-total (etaf-weread--read app :pane-total)
          :detail (and detail (copy-sequence detail))
          :notes (and notes (copy-sequence notes))
          :stats (and stats (copy-sequence stats))
          :account (let ((account (etaf-weread--read app :account)))
                     (and account (copy-sequence account)))
          :summary (etaf-weread--read app :summary)
          :index-query (etaf-weread--read app :index-query)
          :index-syncing (etaf-weread--read app :index-syncing)
          :theme (etaf-weread--read app :theme)
          :loading (etaf-weread--read app :loading)
          :error (etaf-weread--read app :error)
          :message (etaf-weread--read app :message))))

(provide 'etaf-weread-model)
;;; etaf-weread-model.el ends here
