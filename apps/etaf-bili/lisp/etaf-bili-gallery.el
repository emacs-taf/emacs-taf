;;; etaf-bili-gallery.el --- Gallery virtual grid, covers, and viewport sync -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Virtual scrolling gallery view, persistent audio-only footer, cover image
;; fetch/decode queue, viewport synchronization, and safe ETAF runtime/video
;; helper wrappers shared by PiP, playback, and the application shell.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-data)
(require 'etaf-shell)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-bili-theme)
(require 'etaf-bili-service)
(require 'etaf-bili-store)
(require 'etaf-bili-model)
(require 'etaf-bili-views)
(require 'etaf-bili-watch-side)

(declare-function image-size "image.c" (spec &optional pixels frame))

;;; Safe ETAF runtime & video wrappers

(defun etaf-bili--video-state (handle)
  "Return mounted video state for HANDLE, or nil when not mounted."
  (when (and handle (symbolp handle))
    (condition-case nil
        (etaf-video-state handle)
      (user-error nil))))

(defun etaf-bili--video-call (handle fn &rest args)
  "Invoke video control FN on mounted HANDLE with ARGS."
  (when (and handle (symbolp handle))
    (condition-case nil
        (apply fn handle args)
      (user-error nil))))

(defun etaf-bili--display-metrics (runtime)
  "Return display metrics plist for mounted RUNTIME, or nil."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (condition-case nil
        (etaf-display-metrics runtime)
      (etaf-runtime-error nil))))

(defun etaf-bili--runtime-flush (runtime)
  "Flush pending updates on mounted RUNTIME, ignoring unmounted races."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (condition-case nil
        (etaf-runtime-flush runtime)
      (etaf-runtime-error nil))))

(defun etaf-bili--runtime-update-hosts (runtime updates)
  "Push Retained Host UPDATES to mounted RUNTIME."
  (when (and runtime updates (etaf-runtime-mounted-p runtime))
    (condition-case nil
        (etaf-runtime-update-host-contents runtime updates)
      (etaf-runtime-error nil))))

;;; Virtual scrolling & gallery components

(defun etaf-bili--visible-slice (first count layout)
  "Return the virtual row window for FIRST observed row, COUNT and LAYOUT."
  (let* ((across (plist-get layout :across))
         (pitch (1+ (plist-get layout :card-height)))
         (rows (ceiling (float count) across))
         (start-row (min (max 0 (1- rows)) (max 0 (1- first))))
         (visible-rows (min (- rows start-row)
                            (+ 3 (ceiling (float (plist-get layout :body)) pitch))))
         (total (max 0 (1- (* rows pitch))))
         (leading (* start-row pitch))
         (height (max 0 (1- (* visible-rows pitch)))))
    (list :start (* start-row across)
          :end (min count (* (+ start-row visible-rows) across))
          :leading leading :height height
          :trailing (max 0 (- total leading height))
          :total total :rows visible-rows :total-rows rows)))

(defun etaf-bili--has-filter-bar-p (session)
  "Return non-nil when SESSION's current gallery mode displays a filter strip."
  (memq (etaf-value (etaf-bili--session-mode-ref session))
        '(ranking search fav space)))

(defun etaf-bili--focus-search ()
  "Begin editing the catalog SearchField in the current buffer."
  (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
    (etaf-text-input-begin rt 'bili-search)))

(defun etaf-bili--gallery-card-node (session row index layout on-play on-select on-author)
  "Build one virtualized video card node for ROW at INDEX."
  (let* ((bvid (plist-get row :bvid))
         (saved (or (plist-get row :progress)
                    (car-safe (gethash (etaf-bili-store--progress-key bvid 0)
                                       etaf-bili-store--mem-progress)))))
    (etaf-node
     'etaf-bili--video-card
     (list :key bvid :row row :index index
           :selection (etaf-bili--session-selected-ref session)
           :cover (cdr (gethash (plist-get row :cover)
                                (etaf-bili--session-covers session)))
           :resume-sec saved
           :columns (plist-get layout :card-width)
           :image-rows (plist-get layout :cover-rows)
           :height (plist-get layout :card-height)
           :cell-width (plist-get layout :cell-width)
           :cell-height (plist-get layout :cell-height)
           :on-play on-play :on-select on-select :on-author on-author)
     nil)))

(defun etaf-bili--gallery-grid-box (session items first layout on-play on-select on-author)
  "Build the scrollable virtual grid container for gallery ITEMS."
  (let* ((slice (etaf-bili--visible-slice first (length items) layout))
         (start (plist-get slice :start))
         (visible (seq-subseq items start (plist-get slice :end)))
         (width (plist-get layout :grid-columns))
         (card-width (plist-get layout :card-width))
         (height (plist-get layout :card-height))
         (columns (make-list (plist-get layout :across) (list 'ch card-width)))
         (enter-idx (min (1- (length items))
                         (* first (plist-get layout :across))))
         (cards (cl-loop for row in visible for index from start collect
                         (etaf-bili--gallery-card-node
                          session row index layout on-play on-select on-author))))
    (etaf-node
     'box
     (list :ref 'bili-gallery :width (list 'ch width)
           :height (list 'lh (plist-get layout :body)) :overflow 'scroll
           :background-color (etaf-bili-color :bg)
           :region (list :id 'gallery :label "视频" :key "t"
                         :direct t :number-mode 'activate
                         :enter (intern (format "bili-card-%d" enter-idx)))
           :on-scroll (lambda (offset) (etaf-bili--observe-scroll session offset))
           :on-direction (lambda (dir) (etaf-bili--direction session layout dir)))
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (list
        (etaf-node 'box (list :height (list 'lh (plist-get slice :leading))
                              :width 'stretch) nil)
        (etaf-node
         'grid
         (list :width 'stretch :height (list 'lh (plist-get slice :height))
               :background-color (etaf-bili-color :bg)
               :grid-template-columns columns
               :grid-template-rows (make-list (plist-get slice :rows) (list 'lh height))
               :gap '((lh 1) (ch 3)))
         cards)
        (etaf-node 'box (list :height (list 'lh (plist-get slice :trailing))
                              :width 'stretch) nil)))))))

(etaf-define-component etaf-bili--gallery
    (&key session layout on-play on-select on-author on-refresh on-search-prompt)
  "Native scroll owner over a virtual card window with infinite scroll."
  :render
  (let* ((items (etaf-value (etaf-bili--session-items-ref session)))
         (first (etaf-value (etaf-bili--session-visible-row-ref session)))
         (loading (etaf-value (etaf-bili--session-loading-ref session)))
         (error (etaf-value (etaf-bili--session-error-ref session)))
         (width (plist-get layout :grid-columns))
         (card-width (plist-get layout :card-width))
         (height (plist-get layout :card-height))
         (image-rows (plist-get layout :cover-rows))
         (columns (make-list (plist-get layout :across) (list 'ch card-width))))
    (cond
     (error
      (etaf-view
       (column :width (list 'ch width) :item-gap '(lh 1)
         (etaf-alert :variant 'danger :title "暂时无法加载" :message error)
         (etaf-button :label "重试" :ref 'bili-retry
                      :on-press (or on-refresh
                                    (lambda () (etaf-bili-reload session)))))))
     ((and (not loading) (null items))
      (etaf-view
       (etaf-empty :title "没有找到视频"
                   :description "换个关键词或频道，再发现一点有趣的内容。"
                   :action-label "重新搜索"
                   :on-action (or on-search-prompt #'etaf-bili--focus-search))))
     ((null items)
      (etaf-node
       'grid (list :grid-template-columns columns :gap '((lh 1) (ch 3)))
       (cl-loop repeat (plist-get layout :capacity) collect
                (etaf-node 'etaf-bili--skeleton-card
                           (list :columns card-width
                                 :image-rows image-rows
                                 :height height)
                           nil))))
     (t
      (etaf-bili--gallery-grid-box
       session items first layout on-play on-select on-author)))))

(etaf-define-component etaf-bili--footer
    (&key session layout on-return-watch on-toggle-bg-audio
          on-stop-bg-audio on-details)
  "Padded footer aligned flush with the card grid, plus audio-only mini-player."
  :render
  (let* ((count (length (etaf-value (etaf-bili--session-items-ref session))))
         (more (etaf-value (etaf-bili--session-loading-more-ref session)))
         (watch-src (etaf-value (etaf-bili--session-watch-source-ref session)))
         (audio-only (etaf-value (etaf-bili--session-watch-audio-only-ref session)))
         (playing (etaf-value (etaf-bili--session-watch-playing-ref session)))
         (bg-active (and watch-src audio-only))
         (footer-w (or (plist-get layout :grid-columns) (plist-get layout :columns))))
    (if bg-active
        (etaf-view
         (flex :height '(lh 3) :align-items 'center :gap '((lh 0) (ch 2))
               :width (list 'ch footer-w) :padding '((lh 0) (ch 2))
               :background-color (etaf-bili-color :panel2)
               :border-top (etaf-bili--border (etaf-bili-color :accent))
           (text :color (etaf-bili-color :accent) :font-weight 'bold "♫ 正在听")
           (box :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                :overflow 'hidden :wrap-mode 'none
             (text :color (etaf-bili-color :ink)
               (expr (format "%s   %s / %s"
                             (or (plist-get watch-src :title) "")
                             (etaf-bili--clock (etaf-bili--session-watch-position session))
                             (etaf-bili--clock (etaf-bili--session-watch-duration session))))))
           (etaf-bili--watch-chip :icon (if playing 'pause 'play) :soft t
                                  :accent-color (etaf-bili-color :accent)
                                  :help (if playing "暂停音频" "继续播放")
                                  :on-press on-toggle-bg-audio)
           (etaf-bili--watch-chip :label "回剧场" :soft t
                                  :accent-color (etaf-bili-color :ink)
                                  :on-press on-return-watch)
           (etaf-bili--watch-chip :label "停止" :on-press on-stop-bg-audio)
           (etaf-button :ref 'bili-details :label "详情" :variant 'ghost
                        :disabled (= count 0) :on-press on-details)
           (etaf-button :label "?" :variant 'ghost :on-press #'etaf-help)))
      (etaf-view
       (flex :height '(lh 3) :align-items 'center :gap '((lh 0) (ch 2))
             :width (list 'ch footer-w)
         (etaf-label :text (cond
                            (more (format "%d 个视频 · 正在加载下一页…" count))
                            ((> count 0) (format "%d 个视频 · 1~9 直达播放" count))
                            (t "等待新的发现"))
                     :variant 'muted)
         (box :flex-grow 1 :flex-basis '(ch 0))
         (etaf-button :if watch-src :label "回到观影页 (w)" :variant 'ghost
                      :on-press on-return-watch)
         (etaf-button :ref 'bili-details :label "详情" :variant 'ghost
                      :disabled (= count 0) :on-press on-details)
         (etaf-button :label "?" :variant 'ghost :on-press #'etaf-help))))))

;;; Navigation, Selection & Cover Pipeline

(defun etaf-bili--switch-channel (session mode)
  "Switch SESSION to gallery channel MODE."
  (pcase mode
    ('rcmd (etaf-bili-load-rcmd session))
    ('popular (etaf-bili-load-popular session))
    ('ranking (etaf-bili-load-ranking session))
    ('dynamic (etaf-bili-load-dynamic session))
    ('toview (etaf-bili-load-toview session))
    ('history (etaf-bili-load-history session))
    ('fav (etaf-bili-load-favorites session))
    (_ (if (etaf-bili--session-keyword session)
           (etaf-bili-search session (etaf-bili--session-keyword session))
         (etaf-bili--focus-search)))))

(defun etaf-bili--select (session index)
  "Select INDEX without unnecessarily publishing an identical state."
  (unless (= index (etaf-bili--session-selected session))
    (etaf-bili-move session (- index (etaf-bili--session-selected session)))))

(defun etaf-bili--direction (session layout direction)
  "Move SESSION across the card grid using DIRECTION and LAYOUT."
  (etaf-bili-move session (pcase direction
                            ('left -1) ('right 1)
                            ('up (- (plist-get layout :across)))
                            ('down (plist-get layout :across)) (_ 0)))
  (etaf-bili--focus-selected session)
  'handled)

(defun etaf-bili--observe-scroll (session offset)
  "Project OFFSET from the native scroll owner and auto-load next page."
  (unless (etaf-bili--session-disposed session)
    (when-let* ((layout (etaf-value (etaf-bili--session-layout-ref session)))
                (pitch (1+ (plist-get layout :card-height)))
                (first (/ offset pitch)))
      (unless (= first (etaf-value (etaf-bili--session-visible-row-ref session)))
        (etaf-set-value (etaf-bili--session-visible-row-ref session) first)
        (etaf-bili--prepare-covers session))
      (let* ((count (length (etaf-bili--session-items session)))
             (across (max 1 (plist-get layout :across)))
             (total-rows (ceiling (float count) across))
             (vis-rows (max 1 (ceiling (float (plist-get layout :body)) pitch))))
        (when (and (> count 0) (>= (+ first vis-rows 2) total-rows))
          (etaf-bili-load-more session))))))

(defun etaf-bili--library-changed (session reset)
  "Prepare SESSION's resources and reset native scroll only for a new library."
  (when reset
    (etaf-set-value (etaf-bili--session-visible-row-ref session) 0)
    (etaf-next-tick
     (lambda ()
       (when-let* ((buffer (etaf-bili--session-buffer session))
                   (runtime (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
                   ((etaf-host-ref-size runtime 'bili-gallery)))
         (etaf-scroll-to runtime 'bili-gallery 'start)))))
  (etaf-bili--prepare-covers session))

(defun etaf-bili--focus-selected (session)
  "Reveal and focus SESSION's card using the native scroll offset authority."
  (etaf-next-tick
   (lambda ()
     (unless (or (etaf-bili--session-disposed session)
                 (null (etaf-bili--session-items session))
                 (eq (etaf-value (etaf-bili--session-view-mode-ref session)) 'watch))
       (when-let* ((buffer (etaf-bili--session-buffer session))
                   (runtime (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
                   (layout (etaf-value (etaf-bili--session-layout-ref session)))
                   ((etaf-host-ref-size runtime 'bili-gallery)))
         (let* ((row (/ (etaf-bili--session-selected session) (plist-get layout :across)))
                (top (* row (1+ (plist-get layout :card-height))))
                (bottom (+ top (plist-get layout :card-height)))
                (offset (etaf-scroll-offset runtime 'bili-gallery))
                (target (cond ((< top offset) top)
                              ((> bottom (+ offset (plist-get layout :body)))
                               (- bottom (plist-get layout :body)))
                              (t offset))))
           (etaf-scroll-to runtime 'bili-gallery target)
           (etaf-bili--observe-scroll session (etaf-scroll-offset runtime 'bili-gallery))
           (etaf-next-tick
            (lambda ()
              (unless (etaf-bili--session-disposed session)
                (etaf-bili--watch-focus-ref
                 runtime
                 (intern (format "bili-card-%d"
                                 (etaf-bili--session-selected session)))))))))))))

(defun etaf-bili--prepare-covers (session)
  "Prepare cover refs for SESSION's visible rows and their overscan neighbors."
  (unless (etaf-bili--session-disposed session)
    (let* ((table (etaf-bili--session-covers session))
           (items (etaf-bili--session-items session))
           (layout (or (etaf-value (etaf-bili--session-layout-ref session))
                       (etaf-bili--layout nil (etaf-bili--has-filter-bar-p session))))
           (slice (etaf-bili--visible-slice
                   (etaf-value (etaf-bili--session-visible-row-ref session))
                   (length items) layout)))
      (dolist (row items)
        (let ((url (plist-get row :cover)))
          (unless (gethash url table) (puthash url (cons nil (etaf-ref nil)) table))))
      (setf (etaf-bili--session-cover-queue session)
            (delete-dups
             (delq nil
                   (mapcar
                    (lambda (row)
                      (let ((url (plist-get row :cover)))
                        (and (stringp url) (not (string-empty-p url))
                             (null (car (gethash url table))) url)))
                    (seq-subseq items (plist-get slice :start) (plist-get slice :end))))))
      (when (plist-get (etaf-display-capabilities) :pixels)
        (etaf-bili--pump-covers session)))))

(defun etaf-bili--decode-cover (file)
  "Measure downloaded cover image FILE, returning `(:file :size)' or `unavailable'."
  (if (and (stringp file) (file-readable-p file))
      (condition-case _unreadable
          (list :file file :size (image-size (create-image file) t))
        ((file-error error) 'unavailable))
    'unavailable))

(defun etaf-bili--pump-covers (session)
  "Run at most three cover transfers concurrently for SESSION."
  (while (and (not (etaf-bili--session-disposed session))
              (< (etaf-bili--session-cover-active session) 3)
              (etaf-bili--session-cover-queue session))
    (let* ((url (pop (etaf-bili--session-cover-queue session)))
           (entry (gethash url (etaf-bili--session-covers session))))
      (when (and entry (null (car entry)))
        (setcar entry 'loading)
        (cl-incf (etaf-bili--session-cover-active session))
        (let* ((client (etaf-bili--session-client session))
               (op (if (functionp client) :cover :cover-tracked))
               (record nil)
               (handle
                (etaf-bili-client-call
                 client (list :op op :url url)
                 (lambda (reply)
                   (cl-decf (etaf-bili--session-cover-active session))
                   (when record
                     (setf (etaf-bili--session-cover-jobs session)
                           (delq record (etaf-bili--session-cover-jobs session))))
                   (setcar entry 'done)
                   (unless (etaf-bili--session-disposed session)
                     (etaf-set-value
                      (cdr entry)
                      (etaf-bili--decode-cover (plist-get reply :ok)))
                     (etaf-bili--pump-covers session)))))
               (job (if (consp handle) (car handle) handle))
               (tmp (and (consp handle) (cdr handle))))
          (when (or (and (consp job) (etaf-cli-service-p (car job)))
                    (etaf-process-live-p job))
            (setq record (list job entry tmp))
            (push record (etaf-bili--session-cover-jobs session))))))))

(defun etaf-bili--cancel-covers (session)
  "Cancel in-flight cover transfers, reset `cover-active' and clean temp files."
  (dolist (rec (etaf-bili--session-cover-jobs session))
    (pcase-let ((`(,job ,entry ,tmp) rec))
      (when job (etaf-bili--cancel-job job))
      (when (and (consp entry) (eq (car entry) 'loading))
        (setcar entry nil))
      (etaf-bili--safe-delete-file tmp)))
  (maphash (lambda (_url entry)
             (when (and (consp entry) (eq (car entry) 'loading))
               (setcar entry nil)))
           (etaf-bili--session-covers session))
  (setf (etaf-bili--session-cover-jobs session) nil
        (etaf-bili--session-cover-active session) 0))

;;; Viewport synchronization (region-aware + watch resize debounce)

(defun etaf-bili--layout-matches-p (layout viewport cell has-filter)
  "Return non-nil when LAYOUT already represents VIEWPORT, CELL and HAS-FILTER."
  (and layout
       (eql (plist-get layout :width) (max (* 64 (car cell)) (car viewport)))
       (eql (plist-get layout :raw-rows) (cdr viewport))
       (eql (plist-get layout :cell-width) (car cell))
       (eql (plist-get layout :cell-height) (cdr cell))
       (eq (not (null (plist-get layout :has-filter))) (not (null has-filter)))))

(defun etaf-bili--apply-viewport (session viewport cell)
  "Commit computed layout for VIEWPORT and CELL into SESSION."
  (setf (etaf-bili--session-resize-timer session) nil)
  (unless (etaf-bili--session-disposed session)
    (let ((has-filter (etaf-bili--has-filter-bar-p session))
          (current (etaf-value (etaf-bili--session-layout-ref session))))
      (unless (etaf-bili--layout-matches-p current viewport cell has-filter)
        (etaf-set-value
         (etaf-bili--session-layout-ref session)
         (etaf-bili--layout (list (car viewport) (cdr viewport)
                                  (car cell) (cdr cell))
                            has-filter))
        (unless (eq (etaf-value (etaf-bili--session-view-mode-ref session)) 'watch)
          (etaf-bili--prepare-covers session))))))

(defun etaf-bili--sync-viewport (session &optional region-viewport immediate)
  "Lay SESSION out for REGION-VIEWPORT (from `etaf-viewport') or its window.
Commits immediately for native libmpv, non-playing states, height-only
transitions, and when IMMEDIATE is non-nil."
  (when-let* ((buffer (etaf-bili--session-buffer session))
              (runtime (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
              ((etaf-runtime-mounted-p runtime))
              (viewport (or (and (consp region-viewport)
                                 (numberp (car region-viewport))
                                 (numberp (cdr region-viewport))
                                 region-viewport)
                            (etaf-runtime-viewport runtime)
                            (etaf-runtime-window-viewport runtime)))
              (metrics (etaf-bili--display-metrics runtime))
              (cell (cons (max 1 (or (plist-get metrics :char-width) 7))
                          (max 1 (or (plist-get metrics :line-height) 16)))))
    (let* ((win (get-buffer-window buffer t))
           (current (etaf-value (etaf-bili--session-layout-ref session)))
           (committed-rows (plist-get current :raw-rows))
           (has-filter (etaf-bili--has-filter-bar-p session))
           (effective-vp
            (if (and (not immediate) (integerp committed-rows)
                     win (window-live-p win)
                     (etaf-transient-space-borrowed-p win committed-rows))
                (cons (car viewport) committed-rows)
              viewport)))
      (when-let* ((old (etaf-bili--session-resize-timer session)))
        (cancel-timer old)
        (setf (etaf-bili--session-resize-timer session) nil))
      (unless (etaf-bili--layout-matches-p current effective-vp cell has-filter)
        (let* ((in-watch (eq (etaf-value (etaf-bili--session-view-mode-ref session)) 'watch))
               (playing (etaf-value (etaf-bili--session-watch-playing-ref session)))
               (same-width (and current
                                (eql (plist-get current :width)
                                     (max (* 64 (car cell)) (car effective-vp)))))
               (st (and in-watch
                        (etaf-bili--video-state (etaf-bili--session-watch-handle session))))
               (mpv-live (and in-watch
                              (or (etaf-video-mpv-available-p)
                                  (eq (plist-get st :engine) 'mpv)))))
          (if (and (not immediate) in-watch current playing
                   (not mpv-live) (not same-width))
              (setf (etaf-bili--session-resize-timer session)
                    (run-at-time 0.15 nil #'etaf-bili--apply-viewport
                                 session effective-vp cell))
            (etaf-bili--apply-viewport session effective-vp cell)))))))

(provide 'etaf-bili-gallery)
;;; etaf-bili-gallery.el ends here
