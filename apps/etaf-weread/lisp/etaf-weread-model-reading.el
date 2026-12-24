;;; etaf-weread-model-reading.el --- Reading preferences, caches, decoders and layout -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Configuration options, reactive ref accessors, bounded 128-entry book
;; detail/notes caches, backend payload decoders, and responsive layout
;; geometry for `etaf-weread'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-weread-service)
(require 'etaf-weread-index)
(require 'etaf-weread-theme)

(defconst etaf-weread-sections
  '((书架
     (:shelf "全部书架" list)
     (:reading "在读" clock)
     (:finished "读完" check))
    (笔记
     (:notebook "笔记本" lyrics)
     (:index "笔记检索" search))
    (发现
     (:search "搜索书城" star)
     (:stats "阅读统计" chart)))
  "Sidebar groups shown by the reader.
Each group is (GROUP-NAME (SECTION LABEL ICON) ...), where ICON names an
`etaf-ui-icon' in the shared SVG set; SECTION keys are accepted by
`etaf-weread-locate'.")

(defconst etaf-weread--section-subtitles
  '((:shelf . "书架里的全部书")
    (:reading . "最近在读的书")
    (:finished . "已经读完的书")
    (:notebook . "有划线和想法的书")
    (:index . "本地索引的全部划线与想法")
    (:search . "搜索微信读书书城")
    (:stats . "读完与在读 · 累计阅读时长"))
  "One-line explanation shown under each section title.")

(defcustom etaf-weread-page-size 16
  "Book rows shown at once.
`etaf-weread-open' replaces this with the number that fits the window, so the
reader fills the frame it is given; the default only applies to a headless
model created by `etaf-weread-create'."
  :type 'integer
  :group 'etaf-weread)

(defconst etaf-weread--sidebar-columns 22
  "Frame columns the section sidebar occupies.")

(defconst etaf-weread--rail-columns 7
  "Frame columns the glyph-only section rail of a medium layout occupies.")

(defconst etaf-weread--pane-columns 46
  "Frame columns the side pane occupies, including its border and padding.")

(defconst etaf-weread--pane-content-columns 36
  "Usable text columns inside the side pane.
The pane's frame width minus its border and padding.")

(defconst etaf-weread--list-min-columns 70
  "Frame columns the book list needs to render one full row.
The full row spends 50 columns on everything but the title (index, author,
meter, time, badge and the gaps), so a narrower list leaves the title too few
columns to be recognizable and the row reads as broken.")

(defcustom etaf-weread-wide-columns (+ etaf-weread--sidebar-columns
                                       etaf-weread--pane-columns
                                       etaf-weread--list-min-columns)
  "Frame width, in columns, that fits all three reader columns.
At or above this width the reader shows the section sidebar, the book list and
the detail pane at the same time (`wide' layout).  Between
`etaf-weread-medium-columns' and this width it keeps a narrow glyph rail and
shows one pane at a time; below it the sections move into a chip strip.
Derived from the sidebar, the pane and the list's minimum, so the frame can
never show three columns the book list cannot render in."
  :type 'integer
  :group 'etaf-weread)

(defcustom etaf-weread-medium-columns 68
  "Frame width, in columns, that still fits a glyph-only section rail."
  :type 'integer
  :group 'etaf-weread)

(defcustom etaf-weread-list-limit 200
  "Rows requested from the backend for one list load.
A larger shelf is still navigated through the loaded rows; the footer reports
the backend total when the reply is partial."
  :type 'integer
  :group 'etaf-weread)

(defcustom etaf-weread-search-count 25
  "Book results requested for one store search."
  :type 'integer
  :group 'etaf-weread)

(defcustom etaf-weread-detail-follow-delay 0.3
  "Seconds of quiet before the detail pane follows the selection.
Moving through the list faster than this never requests a book that was only
passed over, so browsing stays cheap on the network."
  :type 'number
  :group 'etaf-weread)

(defcustom etaf-weread-library-refresh-interval 120
  "Seconds after which a cached list is refreshed in the background.
A cached list is shown at once when a section is opened, then compared with a
fresh reply; the cache is a display shortcut, never the source of truth.  A
shorter interval keeps the sidebar current at the cost of more requests."
  :type 'number
  :group 'etaf-weread)

(defcustom etaf-weread-prefetch-lists t
  "Whether a mounted reader refreshes sidebar lists while it is idle.
One list at a time is warmed or refreshed in the background, so switching
sections shows current data without waiting for the network."
  :type 'boolean
  :group 'etaf-weread)

(defcustom etaf-weread-prefetch-interval 15
  "Seconds between two background list refreshes while the reader is idle."
  :type 'number
  :group 'etaf-weread)

(defcustom etaf-weread-settings-file
  (locate-user-emacs-file "etaf-weread/settings.eld")
  "File that stores the chosen appearance between sessions.
A new session starts with the theme stored there.  Bind it before creating a
session to keep several profiles apart."
  :type 'file
  :group 'etaf-weread)

;;; ---------------------------------------------------------------------------
;;; Reading preferences, reactive refs and bounded book caches
;;; ---------------------------------------------------------------------------

(defun etaf-weread--ref (app key)
  "Return APP's reactive source named KEY."
  (plist-get app key))

(defun etaf-weread--read (app key)
  "Return APP's current value for KEY, tracked while rendering."
  (etaf-value (etaf-weread--ref app key)))

(defun etaf-weread--write (app key value)
  "Publish VALUE as APP's new value for KEY; return VALUE."
  (let ((ref (etaf-weread--ref app key)))
    (unless (equal (etaf-value ref) value)
      (etaf-set-value ref value))
    value))

(defun etaf-weread--client (app)
  "Return APP's backend client."
  (plist-get app :client))

(defun etaf-weread--note (app text)
  "Show TEXT as the reader's status line message."
  (etaf-weread--write app :message text))

(defun etaf-weread--settings-read ()
  "Return the stored reading preferences as a property plist.
A missing file means the defaults, and a corrupt one is ignored rather than
breaking the session."
  (condition-case nil
      (when (file-readable-p etaf-weread-settings-file)
        (with-temp-buffer
          (insert-file-contents etaf-weread-settings-file)
          (let ((stored (read (current-buffer))))
            (and (listp stored) stored))))
    ((file-error invalid-read-syntax end-of-file) nil)))

(defun etaf-weread--settings-write (app)
  "Store APP's reading preferences for the next session."
  (condition-case error
      (let ((file (or (plist-get app :settings-file) etaf-weread-settings-file)))
        (make-directory (file-name-directory (expand-file-name file)) t)
        (with-temp-file file
          (prin1 (list :theme etaf-weread-theme)
                 (current-buffer))))
    (error
     (etaf-weread--write
      app :message
      (format "无法保存阅读设置：%s" (error-message-string error))))))

(defconst etaf-weread--book-cache-limit 128
  "Maximum per-book entries retained in `:detail-cache' and `:notes-cache'.")

(defun etaf-weread--book-cache-create ()
  "Return a new bounded 128-entry LRU cache backed by `etaf-list-cache'."
  (list :lc (etaf-list-cache-create :interval 86400) :keys nil :puts 0))

(defun etaf-weread--book-cache-get (app slot id)
  "Return cached entry for book ID from APP's SLOT cache, or nil."
  (when-let* ((box (plist-get app slot))
              (lc (plist-get box :lc))
              (rows (etaf-list-cache-rows lc id)))
    (plist-put box :keys (cons id (delete id (plist-get box :keys))))
    (etaf-list-cache-touch lc id)
    (car rows)))

(defun etaf-weread--book-cache-put (app slot id value)
  "Store VALUE under book ID in APP's bounded 128-entry SLOT cache."
  (let* ((box (plist-get app slot))
         (lc (plist-get box :lc))
         (limit etaf-weread--book-cache-limit)
         (keys (cons id (delete id (plist-get box :keys))))
         (puts (1+ (or (plist-get box :puts) 0))))
    (etaf-list-cache-put lc id (list value) 1)
    (while (> (length keys) limit)
      (let ((victim (car (last keys))))
        (setq keys (butlast keys))
        (etaf-list-cache-put lc victim nil 0)))
    (plist-put box :keys keys)
    (plist-put box :puts puts)
    (when (> puts (* 2 limit))
      (let ((fresh (etaf-list-cache-create :interval 86400)))
        (dolist (k (reverse keys))
          (when-let* ((rows (etaf-list-cache-rows lc k)))
            (etaf-list-cache-put fresh k rows 1)))
        (plist-put box :lc fresh)
        (plist-put box :puts (length keys))))
    value))

(defconst etaf-weread--sign-in-command "M-x etaf-weread-login"
  "Command the reader names when the account needs a login.")

(defun etaf-weread--failure-message (message hint code)
  "Return the status-line sentence of a failed request."
  (cond ((equal code "auth")
         (format "%s：%s 登录" message etaf-weread--sign-in-command))
        ((and hint (not (string-empty-p hint))) (format "%s（%s）" message hint))
        (t message)))

(cl-defun etaf-weread--call (app request &key on-ok on-error)
  "Send REQUEST for APP, routing a failure into the visible status line."
  (let ((delivered nil)
        (fail (lambda (message hint code)
                (etaf-weread--write app :error message)
                (etaf-weread--write
                 app :message
                 (etaf-weread--failure-message message hint code))
                (when on-error (funcall on-error message hint code)))))
    (condition-case error
        (etaf-weread-client-call
         (etaf-weread--client app) request
         (lambda (result)
           (setq delivered t)
           (if (eq (car result) :ok)
               (progn
                 (etaf-weread--write app :error nil)
                 (when on-ok (funcall on-ok (cadr result))))
             (funcall fail (or (cadr result) "请求失败")
                      (plist-get (cddr result) :hint)
                      (plist-get (cddr result) :code)))))
      (error (if delivered
                 (signal (car error) (cdr error))
               (funcall fail (error-message-string error) nil nil))))))

;;; ---------------------------------------------------------------------------
;;; Formatting helpers and backend payload decoders
;;; ---------------------------------------------------------------------------

(defun etaf-weread--payload (data)
  "Return the business payload of backend reply DATA."
  (or (plist-get data :data) data))

(defun etaf-weread-format-duration (seconds)
  "Return SECONDS as a compact reading time such as \"1小时13分\" or \"10分\".
Zero or missing time returns an empty string so a row can omit the column."
  (let ((total (max 0 (round (or (and (numberp seconds) seconds) 0)))))
    (if (zerop total)
        ""
      (let ((hours (/ total 3600))
            (minutes (/ (% total 3600) 60)))
        (cond ((and (> hours 0) (> minutes 0))
               (format "%d小时%d分" hours minutes))
              ((> hours 0) (format "%d小时" hours))
              (t (format "%d分" minutes)))))))

(defun etaf-weread-progress-bar (percent &optional width)
  "Return a text progress bar of WIDTH cells for PERCENT (0 to 100)."
  (let* ((width (max 1 (or width 8)))
         (ratio (max 0.0 (min 1.0
                              (/ (float (or (and (numberp percent) percent) 0))
                                 100.0))))
         (filled (round (* ratio width))))
    (concat (make-string filled ?\u2588)
            (make-string (- width filled) ?\u2591))))

(defun etaf-weread--parse-number (value)
  "Return VALUE as a number, or nil when it is empty or not numeric."
  (cond ((numberp value) value)
        ((eq value :false) nil)
        ((not (stringp value)) nil)
        (t (let ((text (string-trim value)))
             (and (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" text)
                  (string-to-number text))))))

(defun etaf-weread--string (value)
  "Return VALUE as a trimmed string, or an empty string."
  (let ((text (cond ((stringp value) value)
                    ((numberp value) (number-to-string value))
                    ((eq value :false) "")
                    (t ""))))
    (string-trim text)))

(defun etaf-weread--list (value)
  "Return VALUE as a list, or nil when it is not one."
  (if (listp value) value nil))

(defun etaf-weread--required-number (value)
  "Return VALUE as a number, defaulting to 0."
  (or (etaf-weread--parse-number value) 0))

(defun etaf-weread--truthy-p (value)
  "Return non-nil when VALUE means true in a backend reply."
  (cond ((eq value t) t)
        ((numberp value) (/= value 0))
        ((stringp value) (member (downcase (string-trim value))
                                 '("true" "1" "yes")))
        (t nil)))

(defun etaf-weread--rating-text (value)
  "Return rating VALUE as \"9.3\", or an empty string."
  (let ((rating (etaf-weread--parse-number value)))
    (if (and rating (> rating 0))
        (if (> rating 10)
            (format "%.1f" (/ rating 10.0))
          (format "%.1f" (float rating)))
      "")))

(defun etaf-weread--progress-text (percent)
  "Return PERCENT as \"36%\", or an empty string when it is missing."
  (let ((percent (etaf-weread--parse-number percent)))
    (if (and percent (> percent 0))
        (format "%d%%" (round percent))
      "")))

(defun etaf-weread--selected-row (app)
  "Return the row APP's selection points at, or nil."
  (nth (etaf-weread--read app :selection) (etaf-weread--read app :rows)))

(defun etaf-weread--item-id (item)
  "Return the book id of ITEM, a row or an id string, or nil."
  (cond ((null item) nil)
        ((listp item) (let ((id (plist-get item :id)))
                        (and id (not (string-empty-p (format "%s" id)))
                             (format "%s" id))))
        ((stringp item) (unless (string-empty-p (string-trim item))
                          (string-trim item)))
        (t (format "%s" item))))

(defun etaf-weread--item-title (item)
  "Return the book title of ITEM, or an empty string."
  (if (listp item) (or (etaf-weread--string (plist-get item :title)) "") ""))

(defun etaf-weread--detail-id (app)
  "Return the book id APP's detail pane is about, or nil."
  (plist-get (etaf-value (etaf-weread--ref app :detail)) :id))

(defun etaf-weread--selected-id (app)
  "Return the book id APP's selection points at, or nil."
  (etaf-weread--item-id (etaf-weread--selected-row app)))

(defun etaf-weread-reader-url (item)
  "Return the WeChat Reading URL of ITEM, or nil."
  (let ((deep-link (and (listp item)
                        (etaf-weread--string (plist-get item :deep-link))))
        (id (etaf-weread--item-id item)))
    (cond ((and deep-link (not (string-empty-p deep-link))) deep-link)
          ((and (stringp item) (string-match-p "\\`https?://" item)) item)
          ((and id (not (string-empty-p id)))
           (format "https://weread.qq.com/web/reader/%s" id))
          (t nil))))

(defun etaf-weread--book-rows (items source)
  "Return book plists ITEMS as list rows for SOURCE."
  (cl-loop
   for item in (etaf-weread--list items)
   for id = (etaf-weread--string (plist-get item :bookId))
   when (not (string-empty-p id))
   collect
   (let* ((counts (plist-get item :counts))
          (notes (etaf-weread--required-number (plist-get counts :notes)))
          (reviews (etaf-weread--required-number (plist-get counts :reviews)))
          (finished (etaf-weread--truthy-p (plist-get item :finished))))
     (list :kind :book
           :id id
           :title (or (etaf-weread--string (plist-get item :title)) "未命名")
           :author (etaf-weread--string (plist-get item :author))
           :category (etaf-weread--string (plist-get item :category))
           :cover (etaf-weread--string (plist-get item :cover))
           :deep-link (etaf-weread--string (plist-get item :deepLink))
           :progress (etaf-weread--required-number (plist-get item :progress))
           :reading-time (etaf-weread--required-number
                          (plist-get item :readingTime))
           :rating (etaf-weread--parse-number (plist-get item :rating))
           :finished finished
           :notes notes
           :reviews reviews
           :in-shelf (etaf-weread--truthy-p (plist-get item :inShelf))
           :badge (pcase source
                    (:notebook
                     (cond ((and (> notes 0) (> reviews 0))
                            (format "✎ %d · ✦ %d" notes reviews))
                           ((> notes 0) (format "✎ %d" notes))
                           ((> reviews 0) (format "✦ %d" reviews))
                           (t "")))
                    (:search (etaf-weread--rating-text (plist-get item :rating)))
                    (_ (cond (finished "读完")
                             ((> notes 0) (format "✎ %d" notes))
                             (t ""))))
           :right (etaf-weread-format-duration
                   (plist-get item :readingTime))))))

(defun etaf-weread--detail-from-data (data id)
  "Return the reader's detail plist built from backend DATA for book ID."
  (let* ((payload (etaf-weread--payload data))
         (book (plist-get payload :book))
         (progress (plist-get payload :progress))
         (counts (plist-get book :counts))
         (finished (etaf-weread--truthy-p (plist-get book :finished))))
    (list :id id
          :title (or (etaf-weread--string (plist-get book :title)) id)
          :author (etaf-weread--string (plist-get book :author))
          :category (etaf-weread--string (plist-get book :category))
          :rating (etaf-weread--rating-text (plist-get book :rating))
          :word-count (etaf-weread--required-number (plist-get book :wordCount))
          :progress (etaf-weread--required-number (plist-get progress :progress))
          :reading-time (etaf-weread--required-number
                         (plist-get progress :readingTime))
          :notes (etaf-weread--required-number (plist-get counts :notes))
          :reviews (etaf-weread--required-number (plist-get counts :reviews))
          :bookmarks (etaf-weread--required-number (plist-get counts :bookmarks))
          :intro (etaf-weread--string (plist-get book :intro))
          :publisher (etaf-weread--string (plist-get book :publisher))
          :translator (etaf-weread--string (plist-get book :translator))
          :published (etaf-weread--string (plist-get book :publishTime))
          :deep-link (or (etaf-weread--string (plist-get book :deepLink))
                         (etaf-weread-reader-url id))
          :finished finished
          :chapters
          (cl-loop for chapter in (etaf-weread--list
                                   (plist-get payload :chapters))
                   collect (list :index (etaf-weread--required-number
                                         (plist-get chapter :chapterIdx))
                                 :title (or (etaf-weread--string
                                             (plist-get chapter :title))
                                            "—")
                                 :words (etaf-weread--required-number
                                         (plist-get chapter :wordCount))
                                 :paid (etaf-weread--truthy-p
                                        (plist-get chapter :paid)))))))

(defun etaf-weread--notes-from-data (data id)
  "Return the highlights plist built from backend DATA for book ID."
  (let* ((payload (etaf-weread--payload data))
         (book (plist-get payload :book))
         (highlights (etaf-weread--list (plist-get payload :highlights)))
         (reviews (etaf-weread--list (plist-get payload :reviews)))
         (leftover (copy-sequence reviews))
         (groups nil))
    (dolist (highlight highlights)
      (let* ((chapter (or (etaf-weread--string
                           (plist-get highlight :chapterName))
                          "未分章"))
             (range (etaf-weread--string (plist-get highlight :range)))
             (thought (seq-find (lambda (review)
                                  (equal (etaf-weread--string
                                          (plist-get review :range))
                                         range))
                                leftover))
             (group (cl-find chapter groups
                             :key (lambda (item) (plist-get item :chapter))
                             :test #'equal)))
        (when thought
          (setq leftover (delq thought leftover)))
        (unless group
          (setq group (list :chapter chapter :items nil))
          (setq groups (append groups (list group))))
        (let* ((bookmark (etaf-weread--string
                          (plist-get highlight :bookmarkId)))
               (row-id (if (string-empty-p bookmark)
                           (format "hl:%s:%s" id range)
                         bookmark))
               (item (list :id row-id
                           :text (etaf-weread--string
                                  (plist-get highlight :markText))
                           :thought (and thought
                                         (etaf-weread--string
                                          (plist-get thought :content)))
                           :time (etaf-weread--required-number
                                  (plist-get highlight :createTime)))))
          (plist-put group :items
                     (append (plist-get group :items) (list item))))))
    (when leftover
      (let ((items nil))
        (cl-loop
         for review in leftover
         for position from 0
         do (let* ((review-id (etaf-weread--string
                               (plist-get review :reviewId)))
                   (row-id (if (string-empty-p review-id)
                               (format "review:%s:%d" id position)
                             (format "review:%s" review-id))))
              (setq items
                    (append items
                            (list (list :id row-id
                                        :text ""
                                        :thought (etaf-weread--string
                                                  (plist-get review :content))
                                        :time (etaf-weread--required-number
                                               (plist-get review
                                                          :createTime))))))))
        (setq groups (append groups
                             (list (list :chapter "其他想法" :items items))))))
    (list :id id
          :title (or (etaf-weread--string (plist-get book :title)) id)
          :count (+ (length highlights) (length reviews))
          :highlights (length highlights)
          :thoughts (length reviews)
          :groups groups)))

(defun etaf-weread--stats-from-data (data)
  "Return the reading statistics built from backend DATA."
  (let ((payload (etaf-weread--payload data)))
    (list :books (etaf-weread--required-number (plist-get data :books))
          :finished (etaf-weread--required-number (plist-get data :finished))
          :reading (etaf-weread--required-number (plist-get data :reading))
          :notes (etaf-weread--required-number (plist-get data :notes))
          :total-seconds (etaf-weread--required-number
                          (plist-get data :total_reading_seconds))
          :total-time (etaf-weread--string (plist-get data :total_reading_time))
          :conclusion (etaf-weread--string (plist-get data :conclusion))
          :finished-books (mapcar #'etaf-weread--string
                                  (etaf-weread--list
                                   (plist-get payload :finished)))
          :reading-books
          (cl-loop for item in (etaf-weread--list (plist-get payload :reading))
                   collect (list :title (etaf-weread--string
                                         (plist-get item :title))
                                 :progress (etaf-weread--required-number
                                            (plist-get item :progress)))))))

;;; ---------------------------------------------------------------------------
;;; Layout fitting and pane geometry
;;; ---------------------------------------------------------------------------

(defun etaf-weread--page-size-for (window &optional layout)
  "Return the book row count that fits WINDOW's height in LAYOUT."
  (let* ((height (if (and window (window-live-p window))
                     (window-body-height window)
                   (frame-height)))
         (chrome (pcase layout
                   ('narrow 16)
                   ('medium 14)
                   (_ 11))))
    (max 1 (- height chrome))))

(defun etaf-weread--pane-rows-for (window layout)
  "Return the content rows of the side pane fitting WINDOW in LAYOUT."
  (let* ((height (if (and window (window-live-p window))
                     (window-body-height window)
                   (frame-height)))
         (chrome (pcase layout
                   ('narrow 16)
                   ('medium 14)
                   (_ 15))))
    (max 1 (- height chrome))))

(defun etaf-weread--window-columns (&optional window)
  "Return WINDOW's body width in columns, or the frame width when it is dead."
  (if (and window (window-live-p window))
      (window-body-width window)
    (frame-width)))

(defun etaf-weread--layout-for (columns)
  "Return the layout COLUMNS columns of text can hold."
  (cond ((>= columns etaf-weread-wide-columns) 'wide)
        ((>= columns etaf-weread-medium-columns) 'medium)
        (t 'narrow)))

(defun etaf-weread--compact-layout-p (app)
  "Return non-nil when APP shows one pane at a time."
  (not (eq (etaf-weread--read app :layout) 'wide)))

(defun etaf-weread--effective-pane (app)
  "Return the pane APP is actually showing."
  (let ((pane (etaf-weread--read app :pane)))
    (if (and (eq pane 'list) (not (etaf-weread--compact-layout-p app)))
        'detail
      pane)))

(defun etaf-weread--list-shown-p (app)
  "Return non-nil when APP's book list fits in the frame."
  (or (not (etaf-weread--compact-layout-p app))
      (eq (etaf-weread--read app :pane) 'list)))

(defun etaf-weread--pane-shown-p (app)
  "Return non-nil when APP's detail or highlight pane fits in the frame."
  (or (not (etaf-weread--compact-layout-p app))
      (memq (etaf-weread--read app :pane) '(detail notes))))

(defun etaf-weread--detail-total (app)
  "Return the scrollable chapter lines of APP's detail pane."
  (length (plist-get (etaf-value (etaf-weread--ref app :detail)) :chapters)))

(defun etaf-weread--notes-lines (groups)
  "Return GROUPS flattened into the lines of the highlight pane."
  (let ((lines nil)
        (position 0))
    (dolist (group groups)
      (push (list :key (cl-incf position)
                  :kind 'chapter
                  :text (or (plist-get group :chapter) ""))
            lines)
      (dolist (item (plist-get group :items))
        (let ((text (or (plist-get item :text) ""))
              (thought (or (plist-get item :thought) "")))
          (cl-incf position)
          (if (string-empty-p text)
              (unless (string-empty-p thought)
                (push (list :key position :kind 'thought :text thought)
                      lines))
            (push (list :key position
                        :kind 'quote :text text :thought thought)
                  lines)))))
    (nreverse lines)))

(defun etaf-weread--notes-total (app)
  "Return the scrollable lines of APP's highlight pane."
  (length (etaf-weread--notes-lines
           (plist-get (etaf-value (etaf-weread--ref app :notes)) :groups))))

(defun etaf-weread--sync-pane-total (app)
  "Recompute the scrollable rows of APP's side pane."
  (let* ((total (pcase (etaf-weread--effective-pane app)
                  ('notes (etaf-weread--notes-total app))
                  (_ (etaf-weread--detail-total app))))
         (page (max 1 (etaf-weread--read app :pane-rows))))
    (etaf-weread--write app :pane-total total)
    (etaf-weread--write app :pane-scroll
                        (max 0 (min (etaf-weread--read app :pane-scroll)
                                    (max 0 (- total page)))))))

(defun etaf-weread--clamp-list-position (app)
  "Keep APP's selection and page inside its current rows."
  (let* ((total (length (etaf-weread--read app :rows)))
         (size (max 1 (etaf-weread--read app :page-size))))
    (etaf-weread--write app :selection
                        (max 0 (min (max 0 (1- total))
                                    (etaf-weread--read app :selection))))
    (etaf-weread--write app :window-start
                        (max 0 (min (etaf-weread--read app :window-start)
                                    (max 0 (- total size)))))
    (etaf-weread--sync-pane-total app)))

(defun etaf-weread--sync-layout (app &optional window)
  "Match APP's layout, pane visibility and row budgets to WINDOW."
  (let* ((buffer (plist-get app :buffer))
         (window (or window
                     (and (buffer-live-p buffer) (get-buffer-window buffer t))))
         (layout (if window
                     (etaf-weread--layout-for
                      (etaf-weread--window-columns window))
                   'wide))
         (size (etaf-weread--page-size-for window layout)))
    (etaf-batch
      (etaf-weread--write app :layout layout)
      (etaf-weread--write app :page-size size)
      (etaf-weread--write app :window-rows
                          (if (and window (window-live-p window))
                              (window-body-height window)
                            (frame-height)))
      (etaf-weread--write app :pane-rows
                          (etaf-weread--pane-rows-for window layout))
      (etaf-weread--clamp-list-position app)
      (etaf-weread--sync-pane-total app))
    layout))

(defun etaf-weread--show-list-pane (app)
  "Bring APP's list pane back into view on a compact layout."
  (when (and (etaf-weread--compact-layout-p app)
             (not (eq (etaf-weread--read app :pane) 'list)))
    (etaf-weread--write app :pane 'list)
    (etaf-weread--sync-layout app)))

(defun etaf-weread--page-rows (app)
  "Return the visible slice of APP's rows as (ROWS START TOTAL)."
  (let* ((rows (etaf-weread--read app :rows))
         (total (length rows))
         (size (max 1 (etaf-weread--read app :page-size)))
         (start (max 0 (min (etaf-weread--read app :window-start)
                            (max 0 (- total size))))))
    (list (seq-subseq rows start (min total (+ start size))) start total)))

(provide 'etaf-weread-model-reading)
;;; etaf-weread-model-reading.el ends here
