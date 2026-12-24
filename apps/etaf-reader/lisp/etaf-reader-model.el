;;; etaf-reader-model.el --- Session state and reading logic -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; A session is a plist of reactive refs that exists without any buffer, so
;; scripts and tests drive the same model the mounted application uses.  All
;; display values are read through `etaf-reader--read' during render, so
;; writing a ref repaints the mounted reader.
;;
;; Line wrapping, viewport metrics and column packing live in
;; `etaf-reader-model-layout'; this module owns session construction, page and
;; chapter navigation, text selection, annotations, search, book lifecycle and
;; reading progress persistence.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-reader-theme)
(require 'etaf-reader-store)
(require 'etaf-reader-library)
(require 'etaf-reader-model-layout)

;;; ---------------------------------------------------------------------------
;;; Session
;;; ---------------------------------------------------------------------------

(defun etaf-reader--make-session (&optional parser theme)
  "Build an unconfigured reader session plist for PARSER and THEME."
  (let ((session (list
                  :parser (or parser etaf-reader-default-parser)
                  :store-file etaf-reader-store-file
                  :cache-directory etaf-reader-cache-directory
                  :history nil
                  :buffer nil
                  :actions nil
                  :display-window-fn nil
                  :view (etaf-ref 'shelf :name 'etaf-reader-view)
                  :message (etaf-ref nil :name 'etaf-reader-message)
                  :books (etaf-ref nil :name 'etaf-reader-books)
                  :states (etaf-ref nil :name 'etaf-reader-states)
                  :filter (etaf-ref 'all :name 'etaf-reader-filter)
                  :shelf-query (etaf-ref "" :name 'etaf-reader-shelf-query)
                  :shelf-sort (etaf-ref 'recent :name 'etaf-reader-shelf-sort)
                  :shelf-page (etaf-ref 0 :name 'etaf-reader-shelf-page)
                  :shelf-cursor (etaf-ref nil :name 'etaf-reader-shelf-cursor)
                  :facet-format (etaf-ref nil :name 'etaf-reader-facet-format)
                  :facet-author (etaf-ref nil :name 'etaf-reader-facet-author)
                  :shelf-notes (etaf-ref nil :name 'etaf-reader-shelf-notes)
                  :shelf-view (etaf-ref 'grid :name 'etaf-reader-shelf-view)
                  :detail (etaf-ref t :name 'etaf-reader-detail)
                  :sidebar (etaf-ref t :name 'etaf-reader-sidebar)
                  :pane-page (etaf-ref 0 :name 'etaf-reader-pane-page)
                  :bookmarks (etaf-ref nil :name 'etaf-reader-bookmarks)
                  :density (etaf-ref 'comfortable :name 'etaf-reader-density)
                  :book (etaf-ref nil :name 'etaf-reader-book)
                  :chapters (etaf-ref nil :name 'etaf-reader-chapters)
                  :chapter (etaf-ref nil :name 'etaf-reader-chapter)
                  :annotations (etaf-ref nil :name 'etaf-reader-annotations)
                  :book-notes (etaf-ref nil :name 'etaf-reader-book-notes)
                  :lines (etaf-ref nil :name 'etaf-reader-lines)
                  :line 0
                  :revision (etaf-ref 0 :name 'etaf-reader-revision)
                  :mode (etaf-ref 'page :name 'etaf-reader-mode)
                  :metrics (etaf-ref (list :columns 40 :rows 20 :spread 1
                                           :layout 'medium :mode 'page)
                                     :name 'etaf-reader-metrics)
                  :window-rows (etaf-ref 0 :name 'etaf-reader-window-rows)
                  :window-columns (etaf-ref 0 :name 'etaf-reader-window-columns)
                  :cursor (etaf-ref nil :name 'etaf-reader-cursor)
                  :selection (etaf-ref nil :name 'etaf-reader-selection)
                  :toolbar (etaf-ref nil :name 'etaf-reader-toolbar)
                  :last-color (etaf-ref "yellow" :name 'etaf-reader-last-color)
                  :last-kind (etaf-ref "highlight" :name 'etaf-reader-last-kind)
                  :drag-last-point nil
                  :note-window-config nil
                  :pane (etaf-ref nil :name 'etaf-reader-pane)
                  :search (etaf-ref nil :name 'etaf-reader-search)
                  :theme (etaf-ref (or theme (etaf-reader-initial-mode))
                                   :name 'etaf-reader-theme)
                  :save-timer nil
                  :reading-start (float-time))))
    (plist-put session :drag-handler
               (lambda (gesture) (etaf-reader--drag session gesture)))
    session))

(defun etaf-reader-state (session)
  "Return SESSION's state as a detached plist snapshot."
  (list :view (etaf-reader--read session :view)
        :book (plist-get (etaf-reader--read session :book) :title)
        :chapters (length (etaf-reader--read session :chapters))
        :chapter (plist-get (etaf-reader--read session :chapter) :index)
        :lines (length (etaf-reader--read session :lines))
        :line (etaf-reader--read session :line)
        :mode (etaf-reader--read session :mode)
        :theme (etaf-reader--read session :theme)
        :density (etaf-reader--read session :density)
        :pane (etaf-reader--read session :pane)
        :percent (etaf-reader-percent session)
        :annotations (length (etaf-reader--read session :annotations))
        :selection (etaf-reader--read session :selection)
        :message (etaf-reader--read session :message)))

;;; ---------------------------------------------------------------------------
;;; Navigation
;;; ---------------------------------------------------------------------------

(defun etaf-reader-open-chapter (session index &optional offset)
  "Open chapter INDEX positioned at character OFFSET (or line 0)."
  (let* ((summaries (etaf-reader--read session :chapters))
         (count (length summaries))
         (index (max 0 (min (1- (max 1 count)) index)))
         (title (or (plist-get (etaf-reader--read session :book) :title) "")))
    (etaf-reader-save-quiet session)
    (etaf-batch
      (etaf-reader--write session :message
                          (format "%s · 第 %d/%d 章" title (1+ index) count))
      (etaf-reader-load-chapter session index offset))
    (etaf-reader-schedule-save session)))

(defun etaf-reader-set-filter (session filter)
  "Show rows matching FILTER: all, reading, unread or finished."
  (unless (memq filter '(all reading unread finished))
    (signal 'etaf-reader-error '("无效阅读状态筛选")))
  (etaf-batch
    (etaf-reader--write session :filter filter)
    (etaf-reader--write session :shelf-page 0))
  filter)

(defun etaf-reader-goto-line (session line)
  "Move SESSION's top line to LINE.
Mounted pages use fixed retained text slots, including titles and annotations.
An open dialog or toolbar instead receives an ordinary publication."
  (let* ((line (etaf-reader--clamp-line session line))
         (previous (etaf-reader--read session :line))
         (display-fn (plist-get session :display-window-fn)))
    (unless (equal previous line)
      (etaf-reader--write session :line line)
      (condition-case error-data
          (unless (and display-fn (funcall display-fn session))
            (etaf-reader-repaint session))
        (error
         (etaf-reader--write session :line previous)
         (signal (car error-data) (cdr error-data)))))
    (etaf-reader-schedule-save session)))

(defun etaf-reader-next-page (session)
  "Turn to the next page, moving into the next chapter at the end."
  (let* ((step (etaf-reader--visible-line-count session))
         (current (etaf-reader--read session :line))
         (total (length (etaf-reader--read session :lines))))
    (if (>= (+ current step) total)
        (etaf-reader-next-chapter session)
      (etaf-reader-goto-line session (+ current step)))))

(defun etaf-reader-previous-page (session)
  "Turn to the previous page, moving to the last page of the previous chapter."
  (let* ((page (etaf-reader--page-size session))
         (current (etaf-reader--read session :line)))
    (if (<= current 0)
        (let* ((chapter (etaf-reader--read session :chapter))
               (index (or (plist-get chapter :index) 0)))
          (if (> index 0)
              (progn
                (etaf-reader-open-chapter session (1- index) 0)
                (let* ((total (length (etaf-reader-lines session)))
                       (last-top (* (/ (max 0 (1- total)) (max 1 page)) page)))
                  (when (> last-top 0)
                    (etaf-reader-goto-line session last-top))))
            (etaf-reader-message session "已经是第一章")))
      (etaf-reader-goto-line session (max 0 (- current page))))))

(defun etaf-reader-scroll-lines (session delta)
  "Scroll SESSION by DELTA lines."
  (etaf-reader-goto-line session (+ (etaf-reader--read session :line) delta)))

(defun etaf-reader-next-chapter (session)
  "Open the next chapter."
  (let* ((chapter (etaf-reader--read session :chapter))
         (index (or (plist-get chapter :index) 0))
         (count (length (etaf-reader--read session :chapters))))
    (if (< index (1- count))
        (etaf-reader-open-chapter session (1+ index) 0)
      (etaf-reader-message session "已经是最后一章"))))

(defun etaf-reader-previous-chapter (session)
  "Open the previous chapter."
  (let* ((chapter (etaf-reader--read session :chapter))
         (index (or (plist-get chapter :index) 0)))
    (if (> index 0)
        (etaf-reader-open-chapter session (1- index) 0)
      (etaf-reader-message session "已经是第一章"))))

(defun etaf-reader-goto-percent (session percent)
  "Move SESSION to PERCENT (0-100) of the book."
  (let* ((percent (max 0 (min 100 (round percent))))
         (book (etaf-reader--read session :book))
         (total (max 1 (or (plist-get book :chars) 0)))
         (target (floor (* total (/ percent 100.0))))
         (summaries (etaf-reader--read session :chapters))
         (index 0) (accumulated 0) (found nil))
    (dolist (chapter summaries)
      (unless found
        (let ((chars (or (plist-get chapter :chars) 0)))
          (if (<= target (+ accumulated chars))
              (setq found (or (plist-get chapter :idx) 0))
            (setq accumulated (+ accumulated chars))))))
    (setq index (or found 0))
    (etaf-reader-open-chapter session index (- target accumulated))
    (etaf-reader-message session (format "已到 %d%%" percent))))

;;; ---------------------------------------------------------------------------
;;; Search
;;; ---------------------------------------------------------------------------

(defun etaf-reader-search-book (session query)
  "Search the whole book for QUERY, starting at the current chapter.
Return a plist `(:query :matches :index)' and jump to the first match."
  (let* ((book (etaf-reader--read session :book))
         (summaries (etaf-reader--read session :chapters))
         (start-index (or (plist-get (etaf-reader--read session :chapter) :index)
                          0))
         (ordered (append (seq-drop summaries start-index)
                          (seq-take summaries start-index)))
         (found nil))
    (dolist (summary (append ordered nil))
      (when (< (length found) etaf-reader-search-limit)
        (let* ((index (or (plist-get summary :idx) 0))
               (content (etaf-reader-store-content
                         (etaf-reader--chapter-id (plist-get book :id) index))))
          (when content
            (let ((text (or (plist-get content :text) ""))
                  (position 0)
                  match)
              (while (and (< (length found) etaf-reader-search-limit)
                          (setq match (let ((case-fold-search t))
                                        (string-match (regexp-quote query)
                                                      text position))))
                (push (list :chapter index :start match
                            :end (+ match (length query))
                            :context (replace-regexp-in-string
                                      "[\n\r]+" " "
                                      (substring text (max 0 (- match 12))
                                                 (min (length text)
                                                      (+ match (length query) 32)))))
                      found)
                (setq position (+ match (max 1 (length query))))))))))
    (setq found (nreverse found))
    (let ((state (list :query query :matches found :index 0)))
      (etaf-reader--write session :search state)
      (if found
          (progn (etaf-reader-goto-match session 0)
                 (etaf-reader-message session
                                      (format "共 %d 处匹配" (length found))))
        (etaf-reader-message session "没有找到匹配"))
      state)))

(defun etaf-reader-goto-match (session index)
  "Jump to match INDEX of the active search."
  (let* ((state (etaf-reader--read session :search))
         (matches (plist-get state :matches))
         (count (length matches)))
    (when (> count 0)
      (let* ((index (mod index count))
             (match (nth index matches))
             (chapter (plist-get match :chapter))
             (current (or (plist-get (etaf-reader--read session :chapter) :index)
                          0)))
        (when (/= chapter current)
          (etaf-reader-load-chapter session chapter))
        (let* ((lines (etaf-reader--read session :lines))
               (line (etaf-reader--line-for-offset lines
                                                   (plist-get match :start))))
          (etaf-reader-goto-line session line)
          (etaf-reader-set-selection session (plist-get match :start)
                                     (plist-get match :end))
          (etaf-reader--write session :search
                              (plist-put (copy-sequence state) :index index))
          (etaf-reader-message session
                               (format "%d/%d 处：第 %d 章"
                                       (1+ index) count (1+ chapter))))))))

(defun etaf-reader-search-next (session &optional backward)
  "Jump to the next (or previous) search match."
  (let* ((state (etaf-reader--read session :search)))
    (if (or (null state) (null (plist-get state :matches)))
        (etaf-reader-message session "先搜索（按 s）")
      (etaf-reader-goto-match session
                              (+ (or (plist-get state :index) 0)
                                 (if backward -1 1))))))

;;; ---------------------------------------------------------------------------
;;; Books
;;; ---------------------------------------------------------------------------

(defun etaf-reader--finish-open-book (session book)
  "Display an already-imported BOOK in SESSION and return it."
  (let* ((book (plist-put (copy-sequence book)
                          :title (etaf-reader--book-title book)))
         (chapters (etaf-reader-chapter-summaries (plist-get book :id)))
         (state (and etaf-reader-remember-positions
                     (etaf-reader-store-state (plist-get book :id)))))
    (when (= (length chapters) 0)
      (signal 'etaf-reader-error
              (list (format "这本书没有可读章节：%s" (plist-get book :title)))))
    (etaf-reader-save-now session)
    (plist-put session :history nil)
    (etaf-reader-store-put-book
     (plist-put (copy-sequence book) :opened (floor (float-time))))
    (etaf-batch
      (etaf-reader-sync-metrics session)
      (etaf-reader--write session :book
                          (plist-put (copy-sequence book)
                                     :opened (floor (float-time))))
      (etaf-reader--write session :book-notes
                          (etaf-reader-store-annotations (plist-get book :id)))
      (etaf-reader--write session :chapters chapters)
      (etaf-reader--write session :view 'reader)
      (etaf-reader--write session :pane nil)
      (etaf-reader--write session :selection nil)
      (etaf-reader--write session :cursor nil)
      (etaf-reader--write session :toolbar nil)
      (let ((start-ch (or (plist-get state :chapter) 0)))
        (etaf-reader--write session :message
                            (format "%s · 第 %d/%d 章"
                                    (plist-get book :title)
                                    (1+ start-ch) (length chapters)))
        (etaf-reader-load-chapter session start-ch (plist-get state :offset))))
    (etaf-reader-schedule-save session)
    book))

(defun etaf-reader--open-book-and-then (session book &optional on-opened parser)
  "Open BOOK in SESSION, importing asynchronously in interactive GUI sessions.
Calls ON-OPENED (when non-nil) with the opened book once ready."
  (let* ((eff-parser (or parser (plist-get session :parser)
                         etaf-reader-default-parser))
         (cached (etaf-reader-store-chapters (plist-get book :id)))
         (async-p (and (not cached)
                       (not noninteractive)
                       (buffer-live-p (plist-get session :buffer))
                       (plist-get eff-parser :extract-async))))
    (if async-p
        (let ((store-file (plist-get session :store-file))
              (cache-dir (plist-get session :cache-directory)))
          (etaf-reader-message
           session (format "正在导入《%s》…" (etaf-reader--book-title book)))
          (etaf-reader-library-import-async
           book
           (lambda (imported)
             (let ((etaf-reader-store-file store-file)
                   (etaf-reader-cache-directory cache-dir))
               (etaf-reader-guard
                session
                (lambda ()
                  (let ((opened (etaf-reader--finish-open-book session imported)))
                    (when on-opened (funcall on-opened opened)))))))
           (lambda (msg)
             (etaf-reader-message session msg))
           eff-parser)
          nil)
      (let* ((imported (etaf-reader-library-ensure book eff-parser))
             (opened (etaf-reader--finish-open-book session imported)))
        (when on-opened (funcall on-opened opened))
        opened))))

(defun etaf-reader-open-book (session book &optional parser)
  "Open BOOK in SESSION, importing it first when needed."
  (etaf-reader--open-book-and-then session book nil parser))

(defun etaf-reader-refresh-states (session)
  "Cache every book's reading state in SESSION, keyed by book id."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (row (etaf-reader-store-states))
      (puthash (plist-get row :book) row table))
    (etaf-reader--write session :states table)
    table))

(defun etaf-reader-book-state (session book-id)
  "Return BOOK-ID's cached reading state row, or nil."
  (let ((table (etaf-reader--read session :states)))
    (and (hash-table-p table) (gethash book-id table))))

(defun etaf-reader-books (session)
  "Return SESSION's shelf rows filtered by the current filter.
Reads the cached rows, never the store: the shelf View runs during ETAF's
publication, where touching a Data Controller is a render side effect."
  (let ((books (mapcar (lambda (book)
                         (plist-put (copy-sequence book)
                                    :title (etaf-reader--book-title book)))
                       (etaf-reader--read session :books)))
        (filter (etaf-reader--read session :filter))
        (facet-format (etaf-reader--read session :facet-format))
        (facet-author (etaf-reader--read session :facet-author)))
    (let* ((query (downcase (etaf-reader--read session :shelf-query)))
           (sort-key (etaf-reader--read session :shelf-sort))
           (filtered
            (cl-remove-if-not
             (lambda (book)
               (let* ((state (etaf-reader-book-state session
                                                     (plist-get book :id)))
                      (opened (or (plist-get state :last_read) 0))
                      (percent (or (plist-get state :percent) 0)))
                 (and (string-match-p
                       (regexp-quote query)
                       (downcase (concat (or (plist-get book :title) "") " "
                                         (or (plist-get book :author) ""))))
                      (pcase filter
                        ('reading (and (> opened 0) (< percent 99.9)))
                        ('unread (= opened 0))
                        ('finished (>= percent 99.9))
                        (_ t))
                      (or (null facet-format)
                          (equal (upcase (or (plist-get book :format) ""))
                                 facet-format))
                      (or (null facet-author)
                          (equal (or (plist-get book :author) "") facet-author)))))
             books)))
      (sort filtered
            (lambda (a b)
              (pcase sort-key
                ((or 'title 'author)
                 (let ((key (if (eq sort-key 'title) :title :author)))
                   (string-lessp (or (plist-get a key) "")
                                 (or (plist-get b key) ""))))
                (_ (> (or (plist-get (etaf-reader-book-state
                                      session (plist-get a :id))
                                     :last_read)
                          0)
                      (or (plist-get (etaf-reader-book-state
                                      session (plist-get b :id))
                                     :last_read)
                          0)))))))))

;;; ---------------------------------------------------------------------------
;;; Progress persistence
;;; ---------------------------------------------------------------------------

(defun etaf-reader--state-row (session)
  "Return SESSION's current reading state row."
  (let* ((book (etaf-reader--read session :book))
         (chapter (etaf-reader--read session :chapter))
         (lines (etaf-reader--read session :lines))
         (line (etaf-reader--read session :line))
         (entry (nth (min (max 0 line) (max 0 (1- (length lines)))) lines)))
    (when (and book chapter)
      (list :book (plist-get book :id)
            :chapter (or (plist-get chapter :index) 0)
            :offset (or (plist-get entry :start) 0)
            :percent (etaf-reader-percent session)
            :seconds 0
            :last_read (floor (float-time))))))

(defun etaf-reader-save-now (session)
  "Write SESSION's reading position and time to the store."
  (when (and (etaf-reader--read session :book)
             (etaf-reader--read session :chapter))
    (let* ((row (etaf-reader--state-row session))
           (existing (and row (etaf-reader-store-state (plist-get row :book))))
           (elapsed (if etaf-reader-track-reading-time
                        (max 0 (round (- (float-time)
                                         (or (plist-get session :reading-start)
                                             (float-time)))))
                      0)))
      (when row
        (etaf-reader-store-put-state
         (plist-put row :seconds (+ (or (plist-get existing :seconds) 0) elapsed)))
        (plist-put session :reading-start (float-time))
        (etaf-reader--write session :books (etaf-reader-store-books))
        (etaf-reader-refresh-states session)))
    nil))

(defun etaf-reader-save-quiet (session)
  "Cancel the pending save and write the state now when a position is known."
  (when-let* ((timer (plist-get session :save-timer)))
    (cancel-timer timer)
    (plist-put session :save-timer nil))
  (condition-case nil
      (etaf-reader-save-now session)
    ((etaf-reader-error sqlite-error file-error) nil)))

(defun etaf-reader-schedule-save (session)
  "Schedule SESSION's position save after `etaf-reader-save-delay'."
  (when (plist-get session :buffer)
    (when-let* ((timer (plist-get session :save-timer)))
      (cancel-timer timer))
    (let ((store-file etaf-reader-store-file))
      (plist-put
       session :save-timer
       (run-at-time
        etaf-reader-save-delay nil
        (lambda ()
          (let ((etaf-reader-store-file store-file))
            (plist-put session :save-timer nil)
            (condition-case error-data
                (etaf-reader-save-now session)
              (error
               (etaf-reader-message
                session (format "保存失败：%s"
                                (error-message-string error-data))))))))))))

;;; ---------------------------------------------------------------------------
;;; Guarded actions and interactive gestures
;;; ---------------------------------------------------------------------------

(defun etaf-reader--format-error (error-data)
  "Return a concise user-facing message for ERROR-DATA."
  (if (and (eq (car error-data) 'etaf-reader-error)
           (stringp (cadr error-data))
           (null (cddr error-data)))
      (cadr error-data)
    (error-message-string error-data)))

(defun etaf-reader-guard (session function)
  "Run FUNCTION reporting any failure in SESSION's status line."
  (condition-case error
      (funcall function)
    (etaf-reader-error
     (etaf-reader-message session (etaf-reader--format-error error)))
    (error
     (etaf-reader-message session (format "出错：%s" error)))))

(defun etaf-reader-goto-annotation (session annotation)
  "Jump to ANNOTATION, select its text and close the pane."
  (let ((chapter (or (plist-get annotation :chapter) 0)))
    (etaf-reader-open-chapter session chapter (plist-get annotation :start))
    (etaf-reader-set-selection session (plist-get annotation :start)
                               (plist-get annotation :end))
    (etaf-reader--write session :pane nil)
    (etaf-reader-message session
                         (let ((q (etaf-reader--single-line
                                   (plist-get annotation :quote))))
                           (if (string-empty-p q) "标注" q)))))

(defun etaf-reader--event-posn (gesture)
  "Return the relevant event position list for drag GESTURE.
On release (`drag-mouse-1'), `event-end' holds the drop position while
`event-start' still holds the initial press position."
  (let ((event (plist-get gesture :event)))
    (when (consp event)
      (if (and (or (eq (plist-get gesture :phase) 'end)
                   (and (or (symbolp (car event)) (integerp (car event)))
                        (memq 'drag (event-modifiers (car event)))))
               (consp (nth 2 event)))
          (event-end event)
        (event-start event)))))

(defun etaf-reader--gesture-point (session gesture)
  "Return the (LINE . SOURCE-CHAR) a drag GESTURE points at, or nil."
  (let* ((buffer (plist-get gesture :buffer))
         (posn (etaf-reader--event-posn gesture))
         (position (and posn (posn-point posn))))
    (when (and (buffer-live-p buffer) (integerp position))
      (with-current-buffer buffer
        (when (and (<= (point-min) position) (< position (point-max)))
          (let* ((lines (etaf-reader--read session :lines))
                 (line (get-text-property position 'reader-line)))
            (if line
                (let* ((prop-start (previous-single-property-change
                                    (1+ position) 'reader-line nil (point-min)))
                       (raw-char (- position prop-start))
                       (entry (nth line lines))
                       (shift (if entry (etaf-reader--line-shift entry) 0))
                       (span (if entry (etaf-reader--line-span entry) 0)))
                  (cons line (max 0 (min span (- raw-char shift)))))
              (save-excursion
                (goto-char position)
                (let* ((bol (line-beginning-position))
                       (prev (previous-single-property-change
                              position 'reader-line nil bol))
                       (hit (and prev (> prev bol) (1- prev)))
                       (hit-line (and hit (get-text-property hit 'reader-line))))
                  (when hit-line
                    (let ((entry (nth hit-line lines)))
                      (cons hit-line
                            (if entry (etaf-reader--line-span entry) 0)))))))))))))

(defun etaf-reader--drag (session gesture)
  "Handle a native drag GESTURE for SESSION's text selection."
  (let ((phase (plist-get gesture :phase))
        (point (etaf-reader--gesture-point session gesture)))
    (pcase phase
      ('start
       (plist-put session :drag-last-point point)
       (when (etaf-reader--read session :toolbar)
         (etaf-reader--write session :toolbar nil))
       (if point
           (etaf-reader-begin-selection session (car point) (cdr point))
         (etaf-reader-clear-selection session)))
      ('move
       (when point
         (plist-put session :drag-last-point point)
         (etaf-reader-extend-selection session (car point) (cdr point))))
      ('end
       (let ((target (or point (plist-get session :drag-last-point))))
         (plist-put session :drag-last-point nil)
         (when target
           (etaf-reader-extend-selection session (car target) (cdr target)))
         (if (etaf-reader-selection session)
             (progn
               (etaf-reader--write session :cursor nil)
               (etaf-reader-show-toolbar session))
           (etaf-reader-clear-selection session)
           (let* ((posn (etaf-reader--event-posn gesture))
                  (position (and posn (posn-point posn)))
                  (buffer (plist-get gesture :buffer))
                  (id (and (buffer-live-p buffer) (integerp position)
                           (<= (point-min) position) (< position (point-max))
                           (with-current-buffer buffer
                             (get-text-property position 'reader-annotation)))))
             (when id (etaf-reader-show-annotation-toolbar session id))))))
      ('cancel
       (plist-put session :drag-last-point nil)
       (etaf-reader-clear-selection session)))))

(defun etaf-reader-show-toolbar (session)
  "Show the selection toolbar anchored cleanly outside the selection range."
  (let ((line (etaf-reader-selection-line session))
        (end-line (etaf-reader-selection-end-line session)))
    (when line
      (etaf-reader--write session :toolbar
                          (list :line line :end-line (or end-line line)
                                :annotation nil)))))

(defun etaf-reader-show-annotation-toolbar (session id)
  "Show the toolbar for the annotation ID, scrolling it into view."
  (let* ((rows (etaf-reader--read session :annotations))
         (row (seq-find (lambda (entry) (equal (plist-get entry :id) id)) rows)))
    (when row
      (let* ((lines (etaf-reader--read session :lines))
             (start (or (plist-get row :start) 0))
             (end (or (plist-get row :end) start))
             (line (etaf-reader--line-for-offset lines start))
             (end-line (etaf-reader--line-for-offset lines (max start (1- end))))
             (top (etaf-reader--read session :line))
             (page (max 1 (etaf-reader--page-size session))))
        (unless (and (>= line top) (< line (+ top page)))
          (etaf-reader-goto-line session (- line (mod line page))))
        (etaf-reader--write session :toolbar
                            (list :line line :end-line end-line
                                  :annotation row))))))

(defun etaf-reader-mark-annotation (session id kind color)
  "Change the annotation ID to KIND and COLOR."
  (let* ((rows (etaf-reader--read session :annotations))
         (row (seq-find (lambda (entry) (equal (plist-get entry :id) id)) rows))
         (book (etaf-reader--read session :book)))
    (unless row
      (signal 'etaf-reader-error (list "标注不存在")))
    (let ((updated
           (list :id (plist-get row :id) :book (plist-get row :book)
                 :chapter (plist-get row :chapter) :start (plist-get row :start)
                 :end (plist-get row :end) :kind kind :color color
                 :quote (plist-get row :quote)
                 :note (or (plist-get row :note) "")
                 :created (plist-get row :created)
                 :updated (floor (float-time)))))
      (etaf-reader-store-put-annotation updated)
      (etaf-batch
        (etaf-reader--write session :last-color color)
        (unless (equal kind "note")
          (etaf-reader--write session :last-kind kind))
        (etaf-reader--write session :annotations
                            (etaf-reader-store-annotations
                             (plist-get book :id) (plist-get row :chapter)))
        (etaf-reader--write session :book-notes
                            (etaf-reader-store-annotations (plist-get book :id)))
        (when-let* ((tb (etaf-reader--read session :toolbar))
                    (tb-ann (plist-get tb :annotation))
                    ((equal (plist-get tb-ann :id) id)))
          (etaf-reader--write session :toolbar
                              (list :line (plist-get tb :line)
                                    :end-line (or (plist-get tb :end-line)
                                                  (plist-get tb :line))
                                    :annotation updated))))
      (etaf-reader-message session "标注已更新")
      id)))

(defun etaf-reader--restore-note-window (session buffer)
  "Close note BUFFER and restore SESSION's saved window configuration."
  (let ((config (plist-get session :note-window-config)))
    (plist-put session :note-window-config nil)
    (when (buffer-live-p buffer)
      (kill-buffer buffer))
    (when (and (window-configuration-p config)
               (frame-live-p (window-configuration-frame config))
               (not (minibuffer-window-active-p (selected-window))))
      (set-window-configuration config))))

(defun etaf-reader-write-note (session &optional annotation-id)
  "Edit the thought attached to ANNOTATION-ID, or to the current selection."
  (let* ((rows (etaf-reader--read session :annotations))
         (sel (etaf-reader-selection session))
         (sel-id (and sel
                      (etaf-reader--annotation-id
                       (plist-get (etaf-reader--read session :book) :id)
                       (or (plist-get (etaf-reader--read session :chapter) :index)
                           0)
                       (car sel) (cdr sel))))
         (annotation (or (and annotation-id
                              (seq-find (lambda (row)
                                          (equal (plist-get row :id)
                                                 annotation-id))
                                        rows))
                         (and sel-id
                              (seq-find (lambda (row)
                                          (equal (plist-get row :id) sel-id))
                                        rows)))))
    (if (not (or annotation sel))
        (progn (etaf-reader-message session "先选中一段文字")
               nil)
      (let* ((buffer (get-buffer-create "*etaf-reader 想法*"))
             (session session)
             (annotation annotation)
             (quote-preview (truncate-string-to-width
                             (etaf-reader--single-line
                              (if annotation
                                  (plist-get annotation :quote)
                                (etaf-reader-selection-text session)))
                             36 nil nil "…")))
        (plist-put session :note-window-config (current-window-configuration))
        (with-current-buffer buffer
          (erase-buffer)
          (insert (or (and annotation (plist-get annotation :note)) ""))
          (text-mode)
          (setq-local header-line-format
                      (format "C-c C-c 保存 · C-c C-k 取消  「%s」"
                              quote-preview))
          (local-set-key
           (kbd "C-c C-c")
           (lambda ()
             (interactive)
             (etaf-reader--save-note-buffer session buffer annotation)))
          (local-set-key
           (kbd "C-c C-k")
           (lambda ()
             (interactive)
             (etaf-reader--restore-note-window session buffer))))
        (pop-to-buffer buffer)))))

(defun etaf-reader--save-note-buffer (session buffer annotation)
  "Save the note in BUFFER to ANNOTATION (creating one when needed)."
  (let ((note (string-trim (with-current-buffer buffer (buffer-string))))
        (etaf-reader-store-file (plist-get session :store-file))
        (etaf-reader-cache-directory (plist-get session :cache-directory)))
    (if annotation
        (etaf-reader-annotation-note session (plist-get annotation :id) note)
      (let* ((color (or (etaf-reader--read session :last-color) "blue"))
             (id (etaf-reader-annotate session "note" color)))
        (when id (etaf-reader-annotation-note session id note))))
    (etaf-reader--restore-note-window session buffer)
    (etaf-reader--write session :toolbar nil)))

(defun etaf-reader-add-bookmark (session)
  "Bookmark the top line of the current page."
  (let ((book (etaf-reader--read session :book))
        (chapter (etaf-reader--read session :chapter)))
    (unless (and book chapter)
      (signal 'etaf-reader-error '("请先打开一本书")))
    (let* ((lines (etaf-reader--read session :lines))
           (line (etaf-reader--read session :line))
           (entry (nth (min line (max 0 (1- (length lines)))) lines))
           (offset (or (plist-get entry :start) 0))
           (ch-idx (or (plist-get chapter :index) 0))
           (label-entry
            (or (and entry
                     (not (string-empty-p
                           (etaf-reader--single-line (plist-get entry :text))))
                     entry)
                (seq-find (lambda (row)
                            (not (string-empty-p
                                  (etaf-reader--single-line
                                   (plist-get row :text)))))
                          (nthcdr line lines))))
           (label (let ((text (etaf-reader--single-line
                               (plist-get label-entry :text))))
                    (if (string-empty-p text)
                        (format "第 %d 章" (1+ ch-idx))
                      text)))
           (id (secure-hash 'md5 (format "%s:%d:%d"
                                         (plist-get book :id) ch-idx offset))))
      (etaf-reader-store-put-bookmark
       (list :id id :book (plist-get book :id)
             :chapter ch-idx
             :offset offset
             :label label
             :created (floor (float-time))))
      (etaf-reader-message session "已加书签"))))

(provide 'etaf-reader-model)
;;; etaf-reader-model.el ends here
