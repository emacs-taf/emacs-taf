;;; etaf-org-views-chrome.el --- Section metadata, TOC, bibliography, filter, peek, lightbox and footnotes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure view rendering module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-org-theme)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-state)
(require 'etaf-org-cache)
(require 'etaf-org-assets)
(require 'etaf-org-model)
(require 'etaf-org-env)
(require 'etaf-org-views-inline)

(defun etaf-org--keyword-kind (todo todo-keywords)
  "Return the semantic kind of TODO from TODO-KEYWORDS."
  (when todo
    (let* ((entry (assoc todo todo-keywords))
           (state (cdr entry)))
      (cond
       ((eq state 'done)
        (if (string-match-p "CANCEL\\|ARCHIVE\\|REJECT" (upcase todo)) 'hold 'done))
       ((string-match-p "NEXT\\|STARTED\\|PROGRESS\\|DOING" (upcase todo)) 'progress)
       ((string-match-p "WAIT\\|HOLD\\|BLOCK" (upcase todo)) 'hold)
       (t 'todo)))))

(defun etaf-org--keyword-chip (todo kind env &optional section)
  "Return the single-line inline keyword badge for TODO of KIND in ENV.
Uses a plain `text' node rather than a `box' so it never stretches to a
tall 2.0x rectangle inside H1/H2 headline flex rows."
  (let* ((session (plist-get env :session))
         (lno (and section (etaf-org-section-line-start section)))
         (fg (pcase kind
               ('done (etaf-org--color env :ok))
               ('progress (etaf-org--color env :info))
               ('hold (etaf-org--color env :muted))
               (_ (etaf-org--color env :warn))))
         (bg (pcase kind
               ('done (etaf-org--color env :ok-soft))
               ('progress (etaf-org--color env :info-soft))
               ('hold (etaf-org--color env :panel2))
               (_ (etaf-org--color env :warn-soft)))))
    (if (and etaf-org-interactive-todo session lno)
        (etaf-org--leaf-button
         env (format " %s " todo)
         (lambda () (etaf-org-assets-cycle-todo session lno todo))
         :color fg :background bg :bold t
         :help "点击切换 TODO 状态")
      (etaf-node 'text (list :color fg :background-color bg :font-weight 'bold)
                 (list (format " %s " todo))))))

(defun etaf-org--planning-items (planning env &optional opts)
  "Return inline planning Views for PLANNING in ENV with optional style OPTS."
  (let ((entries nil)
        (overdue (plist-get planning :overdue))
        (due-soon (plist-get planning :due-soon))
        (rel-p (if (plist-member opts :relative-date) (plist-get opts :relative-date) t))
        (over-acc (or (plist-get opts :accent) 'danger))
        (nenv (plist-get opts :env)))
    (dolist (pair '((:scheduled "计划" :date)
                    (:deadline "截止" :date)
                    (:closed "完成" :muted)))
      (when-let* ((stamp (plist-get planning (nth 0 pair))))
        (let* ((is-dl (eq (nth 0 pair) :deadline))
               (col (cond ((and is-dl overdue)
                           (if nenv (etaf-org-accent nenv over-acc)
                             (etaf-org--color env :danger)))
                          ((and is-dl due-soon) (etaf-org--color env :warn))
                          (t (etaf-org--color env (nth 2 pair)))))
               (suffix (if (not rel-p) ""
                         (cond ((and is-dl overdue) "（已逾期）")
                               ((and is-dl due-soon) "（临近）")
                               (t "")))))
          (push (etaf-node 'flex
                           (list :gap '((lh 0) (ch 1)) :align-items 'baseline)
                           (list (etaf-node 'text
                                            (list :color col :font-weight 'bold)
                                            (list (nth 1 pair)))
                                 (etaf-node 'text
                                            (list :color col :font-family (etaf-org--mono))
                                            (list (concat (etaf-org--timestamp-text stamp)
                                                          suffix)))))
                entries))))
    (nreverse entries)))

(defun etaf-org--planning-view (planning env &optional opts)
  "Return the planning line View of PLANNING in ENV with optional OPTS."
  (when-let* ((entries (etaf-org--planning-items planning env opts)))
    (etaf-node 'flex
               (list :width 'stretch :gap '((lh 0) (ch 2))
                     :flex-wrap 'wrap)
               entries)))

(defun etaf-org--format-log-stamp (val)
  "Format parsed or raw string Org timestamp VAL for LOGBOOK display."
  (cond
   ((and (stringp val) (not (string-empty-p val)))
    (if-let* ((parsed (car (etaf-org--parse-timestamp val 0))))
        (etaf-org--timestamp-text parsed)
      (replace-regexp-in-string "\\`[\\[<]\\|[\\]>]\\'" "" val)))
   ((listp val) (etaf-org--timestamp-text val))
   (t "")))

(defun etaf-org--logbook-rows-view (entries notes raw-text env)
  "Render structured LOGBOOK clock ENTRIES and state NOTES cleanly in ENV."
  (let ((muted (etaf-org--color env :muted))
        (ink (etaf-org--color env :ink))
        (accent (etaf-org--color env :accent))
        (faint (etaf-org--color env :faint))
        (mono (etaf-org--mono))
        (rows nil))
    (dolist (e entries)
      (let* ((s (plist-get e :start))
             (en (plist-get e :end))
             (mins (plist-get e :minutes))
             (s-str (etaf-org--format-log-stamp s))
             (e-raw (if en (etaf-org--format-log-stamp en) "进行中"))
             ;; Collapse redundant date prefix when start and end fall on the same day.
             (e-str (if (and en
                             (string-match "\\`\\([0-9-]+ [^ ]+\\) " s-str)
                             (string-prefix-p (concat (match-string 1 s-str) " ") e-raw))
                        (substring e-raw (1+ (length (match-string 1 s-str))))
                      e-raw))
             (dur (if (and (integerp mins) (> mins 0))
                      (format "%d:%02d" (/ mins 60) (% mins 60))
                    "")))
        (push (etaf-node 'flex (list :width 'stretch :column-gap '(ch 2) :translate 'no)
                         (delq nil
                               (list
                                (etaf-node 'text (list :color muted :font-family mono)
                                           (list (format "%s → %s" s-str e-str)))
                                (unless (string-empty-p dur)
                                  (etaf-node 'text (list :color accent :font-family mono
                                                         :font-weight 'bold)
                                             (list dur))))))
              rows)))
    (dolist (n notes)
      (let* ((kind (and (listp n) (plist-get n :kind)))
             (ts (and (listp n) (etaf-org--format-log-stamp (plist-get n :timestamp)))))
        (pcase kind
          ('state
           (let* ((from (or (plist-get n :from) ""))
                  (to (or (plist-get n :to) ""))
                  (change (if (string-empty-p from)
                              (format "→ %s" to)
                            (format "%s → %s" from to))))
             (push (etaf-node 'flex (list :width 'stretch :column-gap '(ch 1)
                                          :flex-wrap 'wrap :translate 'no)
                              (delq nil
                                    (list
                                     (etaf-node 'text (list :color ink :font-weight 'bold
                                                            :font-family mono)
                                                (list change))
                                     (unless (string-empty-p ts)
                                       (etaf-node 'text (list :color faint :font-family mono)
                                                  (list (concat "· " ts)))))))
                   rows)))
          ('note
           (let ((txt (or (plist-get n :text) "")))
             (push (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                              (list (etaf-node 'text (list :color ink)
                                               (list (if (string-empty-p ts)
                                                         (format "• %s" txt)
                                                       (format "• %s · %s" ts txt))))))
                   rows)))
          (_
           (push (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                            (list (etaf-node 'text (list :color ink)
                                             (list (format "• %s" n)))))
                 rows)))))
    (cond
     (rows (nreverse rows))
     ((and (stringp raw-text) (not (string-empty-p raw-text)))
      (list (etaf-node 'box (list :width 'stretch :wrap-mode 'word
                                  :color muted :font-family mono)
                       (list (etaf-node 'text nil (list raw-text)))))))))

(defun etaf-org--section-props-view (properties env)
  "Render expanded PROPERTIES key/value table for a section in ENV."
  (let ((muted (etaf-org--color env :muted))
        (kw (min 22 (max 8 (apply #'max 8
                                  (mapcar (lambda (p) (string-width (car p)))
                                          properties))))))
    (etaf-node 'column
               (list :width 'stretch :item-gap '(lh 0) :translate 'no
                     :border-left (list '(px 2) 'solid (etaf-org--color env :border))
                     :padding-left '(ch 2))
               (mapcar (lambda (pair)
                         (etaf-node
                          'flex (list :width 'stretch :gap '((lh 0) (ch 2)) :align-items 'start)
                          (list
                           (etaf-node 'box (list :width (list 'ch kw) :flex-shrink 0)
                                      (list (etaf-node 'text
                                                       (list :color muted
                                                             :font-family (etaf-org--mono))
                                                       (list (car pair)))))
                           (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'word)
                                      (list (etaf-node 'text
                                                       (list :color (etaf-org--color env :ink)
                                                             :font-family (etaf-org--mono))
                                                       (list (cdr pair))))))))
                       properties))))

(defun etaf-org--section-meta-view (section env hidden)
  "Return one quiet editorial metadata strip for SECTION in ENV."
  (let* ((planning (etaf-org-section-planning section))
         (plan-items (when planning (etaf-org--planning-items planning env)))
         (properties (etaf-org-section-properties section))
         (entries (etaf-org-section-logbook section))
         (notes (etaf-org-section-logbook-notes section))
         (has-log (or entries notes))
         (doc-opts (plist-get (plist-get env :document) :options))
         (show-meta (or hidden (eq (plist-get doc-opts :drawers) t)))
         (log-label
          (when has-log
            (let* ((minutes (cl-loop for entry in entries
                                     sum (or (plist-get entry :minutes) 0)))
                   (total (+ (length entries) (length notes))))
              (if (> minutes 0)
                  (format "记录 %d · %d:%02d" total (/ minutes 60) (% minutes 60))
                (format "记录 %d" total)))))
         (faint (etaf-org--color env :faint))
         (muted (etaf-org--color env :muted))
         (sep (lambda () (etaf-node 'text (list :color faint) '("·"))))
         (strip-items nil))
    (dolist (it plan-items)
      (when strip-items (push (funcall sep) strip-items))
      (push it strip-items))
    (when (and properties (not show-meta))
      (when strip-items (push (funcall sep) strip-items))
      (push (etaf-org--leaf-button
             env (format "属性 %d" (length properties))
             (lambda () (etaf-org--act env :hidden))
             :color muted :hover-variant 'soft
             :help "切换显示属性抽屉（H）")
            strip-items))
    (when (and has-log (not show-meta))
      (when strip-items (push (funcall sep) strip-items))
      (push (etaf-org--leaf-button
             env log-label
             (lambda () (etaf-org--act env :hidden))
             :color muted :hover-variant 'soft
             :help "切换显示工时与状态记录（H）")
            strip-items))
    (let ((expanded
           (when show-meta
             (delq nil
                   (list
                    (when properties (etaf-org--section-props-view properties env))
                    (when has-log
                      (etaf-node 'column
                                 (list :width 'stretch :item-gap '(lh 0)
                                       :border-left (list '(px 2) 'solid (etaf-org--color env :border))
                                       :padding-left '(ch 2))
                                 (cons
                                  (etaf-node 'text (list :color muted :font-weight 'bold)
                                             (list log-label))
                                  (etaf-org--logbook-rows-view
                                   entries notes (etaf-org-section-logbook-text section) env)))))))))
      (when (or strip-items expanded)
        (etaf-node 'column
                   (list :width 'stretch :item-gap '(lh 1) :padding-top '(lh 1))
                   (append
                    (when strip-items
                      (list (etaf-node 'flex
                                       (list :width 'stretch :gap '((lh 0) (ch 1))
                                             :align-items 'center :flex-wrap 'wrap)
                                       (nreverse strip-items))))
                    expanded))))))

(defun etaf-org--tags-view (tags env)
  "Return TAGS as quiet inline muted text in ENV (never stretched grey boxes)."
  (when tags
    (etaf-node 'text
               (list :color (etaf-org--color env :faint)
                     :font-family (etaf-org--mono))
               (list (concat ":" (string-join tags ":") ":")))))

(defun etaf-org--priority-box (priority env)
  "Return the single-line inline priority badge of PRIORITY in ENV."
  (let ((fg (etaf-org--color env (pcase priority
                                   ("A" :danger) ("B" :warn) (_ :muted))))
        (bg (etaf-org--color env (pcase priority
                                   ("A" :danger-soft) ("B" :warn-soft) (_ :panel2)))))
    (etaf-node 'text
               (list :color fg :background-color bg
                     :font-weight 'bold
                     :font-family (etaf-org--mono))
               (list (format " #%s " priority)))))

(defun etaf-org--headline-node (section)
  "Build `etaf-org-node' of type `headline' for SECTION."
  (etaf-org-node-create
   :type 'headline
   :derived (list :level (max 1 (etaf-org-section-level section))
                  :number (etaf-org-section-number section)
                  :todo (etaf-org-section-todo section)
                  :todo-state (etaf-org-section-todo-state section)
                  :priority (etaf-org-section-priority section)
                  :tags (etaf-org-section-effective-tags section)
                  :archived (and (etaf-org-section-archived section) t)
                  :commented (and (etaf-org-section-commented section) t)
                  :has-children (and (etaf-org-section-children section) t))
   :line (etaf-org-section-line-start section)))

(defun etaf-org--toc-entries (document depth)
  "Return filtered outline entries of DOCUMENT up to DEPTH.
Skips COMMENT and excluded sections, and attaches derived section numbers."
  (when depth
    (let ((skip (make-hash-table :test #'equal))
          (nums (make-hash-table :test #'equal)))
      (cl-labels ((walk (sections)
                    (dolist (section sections)
                      (let ((id (etaf-org-section-id section)))
                        (when (or (etaf-org-section-commented section)
                                  (etaf-org-section-excluded section))
                          (puthash id t skip))
                        (when-let* ((n (etaf-org-section-number section)))
                          (puthash id n nums)))
                      (walk (etaf-org-section-children section)))))
        (walk (plist-get document :sections)))
      (cl-loop for entry in (plist-get document :outline)
               for lvl = (nth 0 entry)
               for title = (nth 1 entry)
               for id = (nth 2 entry)
               unless (or (> lvl depth) (gethash id skip))
               collect (let ((num (gethash id nums)))
                         (if (and num (not (string-empty-p num)))
                             (list lvl (concat num " " title) id)
                           entry))))))

(defun etaf-org--toc-row (entry base env &optional active-id)
  "Return one TOC row for ENTRY under BASE indentation."
  (let* ((id (nth 2 entry))
         (selected (and active-id (equal id active-id))))
    (etaf-node 'box
               (list :width 'stretch
                     :padding-left (list 'ch (* 2 (max 0 (- (nth 0 entry) base)))))
               (list (etaf-org--leaf-button
                      env (nth 1 entry)
                      (lambda () (etaf-org--act env :locate id))
                      :selected selected
                      :color (if selected
                                 (etaf-org--color env :accent)
                               (etaf-org--color env :muted))
                      :help "跳到这一节")))))

(defun etaf-org--toc-view (document env)
  "Return inline preamble TOC View of DOCUMENT in ENV."
  (when-let* ((depth (plist-get env :toc-depth))
              (entries (etaf-org--toc-entries document depth)))
    (let* ((base (apply #'min (mapcar (lambda (entry) (nth 0 entry)) entries)))
           (rows (mapcar (lambda (entry) (etaf-org--toc-row entry base env nil))
                         entries)))
      (etaf-node 'box
                 (list :role 'navigation
                       :width 'stretch
                       :border-left (list '(px 2) 'solid (etaf-org--color env :rule))
                       :padding-left '(ch 2)
                       :margin-top '(lh 1)
                       :margin-bottom '(lh 1))
                 (list
                  (etaf-node 'text
                             (list :color (etaf-org--color env :muted)
                                   :font-weight 'bold)
                             (list "目录"))
                  (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil)
                  (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) rows))))))

(defun etaf-org--filter-bar-view (document env)
  "Return live filter toolbar View when `:filter' is active in ENV."
  (when-let* ((filter (plist-get env :filter))
              ((not (string-blank-p filter))))
    (let* ((total (length (plist-get document :outline)))
           (matched 0)
           (session (plist-get env :session)))
      (cl-labels ((count-hits (secs)
                    (dolist (s secs)
                      (when (and (fboundp 'etaf-org--section-matches-filter-p)
                                 (etaf-org--section-matches-filter-p s filter))
                        (cl-incf matched))
                      (count-hits (etaf-org-section-children s)))))
        (count-hits (plist-get document :sections)))
      (etaf-node 'flex
                 (list :width 'stretch :role 'toolbar
                       :justify-content 'space-between :align-items 'center
                       :background-color (etaf-org--color env :accent-soft)
                       :border (list '(px 1) 'solid (etaf-org--color env :accent))
                       :padding '((lh 0) (ch 2))
                       :margin-bottom '(lh 1))
                 (list
                  (etaf-node 'text (list :color (etaf-org--color env :ink))
                             (list (format "筛选：%s（匹配 %d / %d 节）" filter matched total)))
                  (etaf-org--leaf-button
                   env " 清除 "
                   (lambda ()
                     (when (and session (fboundp 'etaf-org--clear-filter))
                       (etaf-org--clear-filter session)))
                   :color (etaf-org--color env :accent)
                   :bold t
                   :help "清除筛选条件"))))))

(defun etaf-org--peek-card-view (env &optional peek-override)
  "Return the floating `etaf-ui-dialog' peek view (`K') when `:peek' is active."
  (when-let* ((peek (or peek-override (plist-get env :peek))))
    (let* ((title (or (plist-get peek :title) "速览"))
           (kind (plist-get peek :kind))
           (body (or (plist-get peek :body) ""))
           (target (plist-get peek :target))
           (session (plist-get env :session))
           (close-fn (lambda () (when session (etaf-org--write session :peek nil)))))
      (etaf-node
       'etaf-ui-dialog
       (list :open t
             :title (if kind (format "%s · %s" kind title) title)
             :width '(ch 60)
             :compact t
             :close-label "关闭"
             :on-close close-fn
             :keys (list (list "K" close-fn "关闭速览")))
       (delq nil
             (list
              (etaf-node 'box (list :width 'stretch :max-height '(lh 8)
                                    :overflow 'scroll :wrap-mode 'word)
                         (list (etaf-node 'text (list :color (etaf-org--color env :ink))
                                          (list body))))
              (when (> (length (split-string body "\n")) 8)
                (etaf-node 'text (list :color (etaf-org--color env :faint))
                           '("↑↓ 滚动查看更多")))
              (when target
                (etaf-node 'flex (list :width 'stretch :padding-top '(lh 1))
                           (list
                            (etaf-node 'etaf-ui-button
                                       (list :label "打开目标 →"
                                             :variant 'primary
                                             :on-press
                                             (lambda ()
                                               (when session
                                                 (etaf-org--write session :peek nil))
                                               (etaf-org--act env :open target)))
                                       nil))))))))))

(defun etaf-org--lightbox-open-external (session media-src pos)
  "Close lightbox in SESSION and hand MEDIA-SRC at POS to external player."
  (etaf-org--write session :lightbox nil)
  (let ((frame (selected-frame)))
    (while (and (frame-live-p frame) (frame-parent frame))
      (setq frame (frame-parent frame)))
    (when (and (frame-live-p frame) (not (eq frame (selected-frame))))
      (if (plist-get (etaf-display-capabilities frame) :graphic)
          (select-frame-set-input-focus frame)
        (select-frame frame))))
  (when (functionp etaf-media-open-video-function)
    (let ((target (if (and (numberp pos) (> pos 0.25) (stringp media-src))
                      (list (if (string-match-p "\\`https?://" (downcase media-src))
                                :url :file)
                            media-src :start (float pos))
                    media-src)))
      (funcall etaf-media-open-video-function target))))

(defun etaf-org--lightbox-view (env &optional lightbox-override)
  "Return `etaf-media-viewer' overlay View when `:lightbox' is active in ENV."
  (when-let* ((lightbox (or lightbox-override (plist-get env :lightbox)))
              (session (plist-get env :session))
              (items (plist-get lightbox :items))
              (count (length items))
              (idx (min (max 0 (or (plist-get lightbox :index) 0)) (max 0 (1- count))))
              (current (nth idx items)))
    (let* ((src (plist-get current :src))
           (kind (or (plist-get current :kind) (etaf-media-kind src) 'image))
           (caption (plist-get current :caption))
           (size (plist-get current :source-size))
           (loop-p (plist-get current :loop)))
      (etaf-node
       'etaf-media-viewer
       (append
        (list :open t :kind kind :src src
              :title (or caption
                         (if (etaf-doc-cache-http-url-p src) src (file-name-nondirectory src)))
              :subtitle (when (> count 1) (format "%d / %d" (1+ idx) count))
              :caption caption
              :on-close (lambda () (etaf-org--write session :lightbox nil))
              :on-previous (when (> count 1)
                             (lambda ()
                               (etaf-org--write session :lightbox
                                                (list :items items :index (mod (1- idx) count)))))
              :on-next (when (> count 1)
                         (lambda ()
                           (etaf-org--write session :lightbox
                                            (list :items items :index (mod (1+ idx) count))))))
        (when size (list :source-size size))
        (when-let* ((dur (plist-get current :duration))) (list :duration dur))
        (when-let* ((sp (plist-get lightbox :start-position))) (list :start-position sp))
        (when (and (eq kind 'video)
                   (plist-get (etaf-display-capabilities) :pixel-stream)
                   (not noninteractive))
          (list :audio (not (plist-get current :muted))))
        (when (and (eq kind 'video) (functionp etaf-media-open-video-function))
          (list :on-open-player
                (lambda (media-src pos)
                  (etaf-org--lightbox-open-external session media-src pos))))
        (when (or loop-p (eq kind 'animation)) (list :loop t)))
       nil))))

(etaf-define-component etaf-org--overlay-layer (&key session env)
  "Isolated overlay host subscribing to `:peek' and `:lightbox'.
Prevents opening, closing and gallery browsing in `etaf-media-viewer' from
re-rendering the enclosing Org document."
  :render
  (when session
    (let* ((peek (etaf-org--read session :peek))
           (lightbox (etaf-org--read session :lightbox))
           (children (delq nil
                           (list (when peek (etaf-org--peek-card-view env peek))
                                 (when lightbox (etaf-org--lightbox-view env lightbox))))))
      (when children
        (etaf-node 'fragment nil children)))))

(defun etaf-org--collect-footnote-labels-inlines (inlines set)
  "Record footnote reference labels from INLINES into hash table SET."
  (dolist (node inlines)
    (pcase (plist-get node :type)
      ('footnote-ref
       (when-let* ((lbl (plist-get node :label)))
         (puthash lbl t set)))
      ((or 'emphasis 'mark 'spoiler)
       (etaf-org--collect-footnote-labels-inlines (plist-get node :children) set))
      ('link
       (etaf-org--collect-footnote-labels-inlines (plist-get node :desc) set)))))

(defun etaf-org--collect-footnote-labels-blocks (blocks set)
  "Record footnote reference labels from BLOCKS into hash table SET."
  (dolist (b blocks)
    (let ((b (if (etaf-org-node-p b) (etaf-org-node-block b) b)))
      (when (listp b)
        (when-let* ((inls (plist-get b :inlines)))
          (etaf-org--collect-footnote-labels-inlines inls set))
        (when-let* ((items (plist-get b :items)))
          (dolist (it items)
            (etaf-org--collect-footnote-labels-inlines (plist-get it :term) set)
            (etaf-org--collect-footnote-labels-blocks (plist-get it :blocks) set)))
        (when-let* ((rows (plist-get b :rows)))
          (dolist (row rows)
            (dolist (cell (plist-get row :cells))
              (etaf-org--collect-footnote-labels-inlines (plist-get cell :inlines) set))))
        (when-let* ((kids (or (plist-get b :children) (plist-get b :blocks))))
          (etaf-org--collect-footnote-labels-blocks kids set))))))

(defun etaf-org--visible-footnote-set (document filter)
  "Return hash table of footnote labels referenced in visible sections."
  (let ((set (make-hash-table :test #'equal)))
    (etaf-org--collect-footnote-labels-blocks (plist-get document :preamble) set)
    (cl-labels ((walk (secs)
                  (dolist (sec secs)
                    (when (or (null filter)
                              (not (fboundp 'etaf-org--section-matches-filter-p))
                              (etaf-org--section-matches-filter-p sec filter))
                      (etaf-org--collect-footnote-labels-inlines
                       (etaf-org-section-title-inlines sec) set)
                      (etaf-org--collect-footnote-labels-blocks
                       (etaf-org-section-body sec) set))
                    (walk (etaf-org-section-children sec)))))
      (walk (plist-get document :sections)))
    set))

(defun etaf-org--footnote-item-view (footnote env session)
  "Render one FOOTNOTE entry row in ENV for SESSION."
  (let ((label (plist-get footnote :label))
        (blocks (plist-get footnote :blocks))
        (inlines (plist-get footnote :inlines)))
    (etaf-node 'flex
               (list :width 'stretch :gap '((lh 0) (ch 1))
                     :align-items 'start
                     :ref (etaf-org--footnote-ref label))
               (list
                (etaf-node 'box (list :width '(ch 4) :flex-shrink 0)
                           (list (etaf-node 'text
                                            (list :color (etaf-org--color env :accent)
                                                  :font-weight 'bold
                                                  :font-family (etaf-org--mono))
                                            (list (format "[%d]" (plist-get footnote :number))))))
                (etaf-node 'column
                           (list :width 'stretch
                                 :item-gap (list 'lh (if (> (length blocks) 1) 1 0)))
                           (append
                            (if blocks
                                (etaf-org--render-blocks blocks env)
                              (list (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                               (etaf-org--inline-nodes inlines env))))
                            (list
                             (etaf-org--leaf-button
                              env "↩ 返回正文"
                              (lambda ()
                                (when (and session (fboundp 'etaf-org--return-from-footnote))
                                  (etaf-org--return-from-footnote session label)))
                              :color (etaf-org--color env :accent)
                              :role 'link
                              :help "返回脚注引用处"))))))))

(defun etaf-org--footnotes-view (document env)
  "Return the footnote section of DOCUMENT in ENV.
Honors `#+OPTIONS: f:nil', filters footnotes when `:filter' is active,
and attaches deterministic `:ref' anchors for `etaf-org--jump-footnote'."
  (let* ((doc-opts (plist-get document :options))
         (fn-enabled (if (plist-member doc-opts :footnotes)
                         (plist-get doc-opts :footnotes)
                       t))
         (filter (plist-get env :filter))
         (all-fn (and fn-enabled (plist-get document :footnotes)))
         (footnotes
          (if (and all-fn filter (not (string-blank-p filter)))
              (let ((vis (etaf-org--visible-footnote-set document filter)))
                (cl-remove-if-not (lambda (fn) (gethash (plist-get fn :label) vis))
                                  all-fn))
            all-fn)))
    (when footnotes
      (let ((session (plist-get env :session)))
        (etaf-node 'column
                   (list :width 'stretch :item-gap '(lh 1) :padding-top '(lh 2))
                   (cons (etaf-node 'etaf-ui-divider
                                    (list :orientation 'horizontal :label "脚注")
                                    nil)
                         (mapcar (lambda (fn) (etaf-org--footnote-item-view fn env session))
                                 footnotes)))))))

(defun etaf-org--toc-index-column (env title items empty-label fmt-fn)
  "Render a bordered index column with TITLE and ITEMS formatted by FMT-FN."
  (let ((muted (etaf-org--color env :muted)))
    (etaf-node 'column
               (list :width 'stretch :item-gap '(lh 0)
                     :border-left (list '(px 2) 'solid (etaf-org--color env :rule))
                     :padding-left '(ch 2))
               (cons (etaf-node 'text (list :color muted :font-weight 'bold) (list title))
                     (if items
                         (mapcar (lambda (item)
                                   (let ((sid (plist-get item :section-id))
                                         (lbl (funcall fmt-fn item)))
                                     (if sid
                                         (etaf-org--leaf-button
                                          env lbl
                                          (lambda () (etaf-org--act env :locate sid))
                                          :color (etaf-org--color env :link))
                                       (etaf-node 'text (list :color muted) (list lbl)))))
                                 items)
                       (list (etaf-node 'text (list :color muted) (list empty-label))))))))

(defun etaf-org--toc-directive-view (block env)
  "Render inline `#+TOC: headlines N | tables | listings' BLOCK."
  (let* ((kind (or (plist-get block :kind) "headlines"))
         (depth (or (plist-get block :depth) 3))
         (doc (plist-get env :document)))
    (pcase kind
      ("tables"
       (etaf-org--toc-index-column
        env "表格目录" (plist-get doc :tables-index) "（无表格）"
        (lambda (tbl) (format "表 %d · %s" (plist-get tbl :number) (plist-get tbl :caption)))))
      ("listings"
       (etaf-org--toc-index-column
        env "代码清单" (plist-get doc :listings-index) "（无命名代码块）"
        (lambda (it)
          (format "%s%s" (plist-get it :caption)
                  (if (plist-get it :lang) (format " (%s)" (plist-get it :lang)) "")))))
      (_
       (etaf-org--toc-view doc (plist-put (copy-sequence env) :toc-depth depth))))))

(defun etaf-org--bibliography-item-view (env idx key entry)
  "Render numbered bibliography item IDX for KEY and ENTRY in ENV."
  (let* ((au (or (plist-get entry :author) "未知作者"))
         (yr (plist-get entry :year))
         (ti (or (plist-get entry :title) key))
         (doi (plist-get entry :doi))
         (body-text (if entry
                        (format "%s%s. %s." au (if yr (format " (%s)" yr) "") ti)
                      (format "@%s（未在参考文献库中找到）" key))))
    (etaf-node
     'flex (list :width 'stretch :column-gap '(ch 1) :align-items 'start)
     (list
      (etaf-node 'box (list :width '(ch 4) :flex-shrink 0)
                 (list (etaf-node 'text
                                  (list :color (etaf-org--color env :accent)
                                        :font-family (etaf-org--mono)
                                        :font-weight 'bold)
                                  (list (format "[%d]" idx)))))
      (etaf-node 'column (list :flex-basis '(ch 0) :flex-grow 1 :item-gap '(lh 0))
                 (delq nil
                       (list
                        (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                   (list (etaf-node 'text
                                                    (list :color (etaf-org--color env :ink))
                                                    (list body-text))))
                        (when (and doi (not (string-empty-p doi)))
                          (etaf-org--leaf-button
                           env (format "doi:%s ↗" doi)
                           (lambda () (etaf-org--act env :open (concat "doi:" doi)))
                           :role 'link :color (etaf-org--color env :link)
                           :help (concat "https://doi.org/" doi))))))))))

(defun etaf-org--print-bibliography-view (env)
  "Render `#+PRINT_BIBLIOGRAPHY:' block from ENV's loaded bibliography table."
  (let* ((bib (plist-get env :bibliography))
         (doc (plist-get env :document))
         (cited (plist-get doc :citations))
         (keys (or cited
                   (when (hash-table-p bib)
                     (let (ks) (maphash (lambda (k _v) (push k ks)) bib) (sort ks #'string<)))))
         (idx 0))
    (etaf-node 'column
               (list :width 'stretch :item-gap '(lh 1)
                     :background-color (etaf-org--color env :panel)
                     :border (etaf-org--hairline env)
                     :padding '((lh 1) (ch 2)))
               (cons (etaf-node 'text (list :color (etaf-org--color env :heading)
                                            :font-weight 'bold)
                                (list "参考文献"))
                     (if (and keys (hash-table-p bib) (> (hash-table-count bib) 0))
                         (mapcar (lambda (k)
                                   (cl-incf idx)
                                   (etaf-org--bibliography-item-view env idx k (gethash k bib)))
                                 keys)
                       (list (etaf-node 'text (list :color (etaf-org--color env :muted))
                                        (list "（未加载本地参考文献库或无引用条目）"))))))))

(provide 'etaf-org-views-chrome)
;;; etaf-org-views-chrome.el ends here
