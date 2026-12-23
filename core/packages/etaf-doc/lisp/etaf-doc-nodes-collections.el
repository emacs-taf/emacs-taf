;;; etaf-doc-nodes-collections.el --- Shared collection container views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared collection and data-display container views used by both `etaf-md'
;; and `etaf-org': `steps', `timeline' (vertical & horizontal), `stats'/`stat'
;; (with sparklines), `field' (parameter card & booktabs list), `file-tree'
;; and `chat'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-ctx)
(require 'etaf-doc-widgets)

;;; ---------------------------------------------------------------------------
;;; Sparkline & Steps
;;; ---------------------------------------------------------------------------

(defun etaf-doc-node-sparkline (text)
  "Convert comma/space-separated numbers in TEXT to an eighth-block sparkline."
  (let ((nums (delq nil
                    (mapcar (lambda (tok)
                              (when (string-match-p "\\`-?[0-9]+\\(?:\\.[0-9]+\\)?\\'" tok)
                                (string-to-number tok)))
                            (split-string (or text "") "[, \t]+" t)))))
    (when nums
      (let* ((glyphs ["▁" "▂" "▃" "▄" "▅" "▆" "▇" "█"])
             (lo (apply #'min nums))
             (hi (apply #'max nums))
             (span (float (- hi lo))))
        (mapconcat
         (lambda (v)
           (aref glyphs
                 (if (<= span 0.0) 3
                   (min 7 (max 0 (round (* 7.0 (/ (- v lo) span))))))))
         nums "")))))

(defun etaf-doc-nodes--steps-fallback (ctx props)
  "Render headless vertical `steps' View in CTX from PROPS."
  (let ((items (plist-get props :items))
        (start (or (plist-get props :start) 1))
        (list-style (or (plist-get props :list-style) 'decimal))
        (accent (etaf-doc-ctx-accent ctx 'primary))
        (muted (etaf-doc-ctx-muted ctx))
        (ink (etaf-doc-ctx-ink ctx)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 1))
     (cl-loop
      for item in items
      for idx from start
      for label = (or (plist-get item :label) "")
      for content = (plist-get item :content)
      for marker = (pcase list-style
                     ('decimal (etaf-node 'text (list :color accent :font-weight 'bold)
                                          (list (format "%d." idx))))
                     ('bullet (etaf-node 'text (list :color accent :font-weight 'bold)
                                         (list "•")))
                     (_ nil))
      for body = (cond
                  ((functionp content) (funcall content))
                  ((and (stringp content) (not (string-blank-p content)))
                   (etaf-node 'text (list :color muted) (list content))))
      collect
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (delq nil
             (list
              (etaf-node 'flex (list :width 'stretch :column-gap '(ch 1)
                                     :align-items 'center)
                         (delq nil
                               (list marker
                                     (etaf-node 'text (list :color ink :font-weight 'bold)
                                                (list label)))))
              (when body
                (etaf-node 'box (list :width 'stretch
                                      :padding-left (if (eq list-style 'none) '(ch 0) '(ch 3)))
                           (list body))))))))))

(defun etaf-doc-node-steps-view (ctx items &optional opts)
  "Render vertical `steps' View for ITEMS in CTX."
  (if (and (null items) (plist-get opts :empty-text))
      (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                 (list (plist-get opts :empty-text)))
    (let ((props (list :orientation 'vertical
                       :start (max 0 (or (etaf-doc-ctx-attr ctx :start) 1))
                       :list-style (or (etaf-doc-ctx-attr ctx :list-style) 'decimal)
                       :current 0
                       :items items)))
      (or (etaf-doc-ctx-component ctx 'steps props)
          (etaf-doc-nodes--steps-fallback ctx props)))))

;;; ---------------------------------------------------------------------------
;;; Timeline (vertical & horizontal)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-nodes--timeline-status-color (ctx status)
  "Return accent color for timeline STATUS in CTX."
  (pcase status
    ('success (etaf-doc-ctx-accent ctx 'success))
    ('warning (etaf-doc-ctx-accent ctx 'warning))
    ('danger (etaf-doc-ctx-accent ctx 'danger))
    ('info (etaf-doc-ctx-accent ctx 'info))
    (_ (etaf-doc-ctx-accent ctx 'primary))))

(defun etaf-doc-nodes--timeline-horizontal (ctx events card-p event-body-fn)
  "Paint EVENTS as a horizontal timeline with continuous top rail."
  (let* ((count (length events))
         (avail (etaf-doc-ctx-available-width ctx))
         (col-w (max 14 (floor (/ (- avail (* 2 (max 0 (1- count)))) count))))
         (rule-color (or (etaf-doc-ctx-color ctx :border) (etaf-doc-ctx-muted ctx)))
         (surface (etaf-doc-ctx-surface ctx 'raised)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (list
      (etaf-node
       'flex (list :width 'stretch :column-gap '(ch 2) :align-items 'center
                   :margin-bottom '(lh 0))
       (cl-loop for ev in events
                for idx from 0
                for last = (= idx (1- count))
                for status = (etaf-doc-ctx-attr ctx :status ev)
                for dot-color = (etaf-doc-nodes--timeline-status-color ctx status)
                collect
                (etaf-node
                 'flex (list :flex-basis '(ch 0) :flex-grow 1 :width 'stretch
                             :column-gap '(ch 1) :align-items 'center)
                 (delq nil
                       (list
                        (etaf-node 'text (list :color dot-color :font-weight 'bold)
                                   (list "●"))
                        (unless last
                          (etaf-node 'text (list :color rule-color)
                                     (list (make-string (max 3 (- col-w 2)) ?─)))))))))
      (etaf-node
       'flex (list :width 'stretch :column-gap '(ch 2) :align-items 'stretch)
       (cl-loop for ev in events
                for status = (etaf-doc-ctx-attr ctx :status ev)
                for accent-col = (etaf-doc-nodes--timeline-status-color ctx status)
                for title = (or (etaf-doc-ctx-attr ctx :title ev) "")
                for time = (etaf-doc-ctx-attr ctx :time ev)
                for inner-w = (max 8 (- col-w (if card-p 6 2)))
                for body = (funcall event-body-fn ctx ev inner-w nil)
                collect
                (etaf-node
                 'column
                 (append
                  (list :flex-basis '(ch 0) :flex-grow 1 :width 'stretch
                        :item-gap '(lh 0))
                  (if card-p
                      (list :background-color surface
                            :border (etaf-doc-ctx-hairline ctx)
                            :padding '((lh 1) (ch 2)))
                    (list :padding '((lh 0) (ch 0)))))
                 (delq nil
                       (list
                        (when time
                          (etaf-node 'text (list :color accent-col :font-weight 'bold)
                                     (list time)))
                        (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                                   (list (etaf-node 'text (list :font-weight 'bold)
                                                    (list title))))
                        (when body
                          (etaf-node 'box (list :margin-top '(lh 1) :width 'stretch)
                                     (list body))))))))))))

(defun etaf-doc-nodes--timeline-vertical-item (ctx item index list-style line)
  "Render one vertical timeline ITEM at INDEX under LIST-STYLE in CTX."
  (let* ((title (or (plist-get item :title) ""))
         (time (plist-get item :time))
         (status (plist-get item :status))
         (status-variant (if (and (consp status) (plist-get status :variant))
                             (plist-get status :variant)
                           status))
         (status-text (if (consp status) (plist-get status :text)
                        (and status (symbol-name status))))
         (content (plist-get item :content))
         (body (cond
                ((functionp content) (funcall content))
                ((and (stringp content) (not (string-blank-p content)))
                 (etaf-node 'text (list :color (etaf-doc-ctx-ink ctx)) (list content)))))
         (indent (if (eq list-style 'none) '(ch 0) '(ch 2)))
         (marker
          (pcase list-style
            ('decimal (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                                 (list (format "%d." index))))
            ('bullet (etaf-node 'text
                                (list :color (etaf-doc-nodes--timeline-status-color
                                              ctx status-variant)
                                      :font-weight 'bold)
                                (list "●")))
            (_ nil))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0)
                   :border-left line :padding '((lh 0) (ch 2) (lh 1) (ch 2)))
     (delq nil
           (list
            (etaf-node
             'flex (list :width 'stretch :gap '((lh 0) (ch 1)) :align-items 'center)
             (delq nil
                   (list marker
                         (etaf-node 'text (list :font-weight 'bold) (list title))
                         (when status-text
                           (etaf-doc-widget-status-badge
                            (etaf-doc-ctx-palette ctx) status-text
                            (if (memq status-variant '(success warning danger info))
                                status-variant
                              'info))))))
            (when body
              (etaf-node 'box (list :width 'stretch :padding-left indent)
                         (list body)))
            (when time
              (etaf-node 'box (list :width 'stretch :padding-left indent)
                         (list (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                                          (list time))))))))))

(defun etaf-doc-nodes--timeline-fallback (ctx props)
  "Render headless vertical `timeline' View in CTX from PROPS."
  (let ((items (plist-get props :items))
        (list-style (or (plist-get props :list-style) 'bullet))
        (start (or (plist-get props :start) 1))
        (line (etaf-doc-ctx-hairline ctx)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (cl-loop for item in items
              for index from start
              collect (etaf-doc-nodes--timeline-vertical-item
                       ctx item index list-style line)))))

(defun etaf-doc-nodes--timeline-vertical-items (ctx inner-ctx events card-p body-fn)
  "Build vertical timeline item plists for EVENTS in CTX."
  (cl-loop for ev in events
           for idx from 0
           collect
           (let* ((event ev)
                  (status (etaf-doc-ctx-attr ctx :status event))
                  (badge (when (memq status '(success warning danger info))
                           (list :text (pcase status
                                         ('success "成功")
                                         ('warning "警告")
                                         ('danger "错误")
                                         (_ "说明"))
                                 :variant status))))
             (list :key idx
                   :title (or (etaf-doc-ctx-attr ctx :title event) "")
                   :time (etaf-doc-ctx-attr ctx :time event)
                   :status badge
                   :content (lambda ()
                              (funcall body-fn inner-ctx event nil card-p))))))

(defun etaf-doc-node-timeline-view (ctx events &optional opts)
  "Render vertical or horizontal `timeline' View for EVENTS in CTX.
OPTS accepts `:event-body-fn' `(fn CTX EVENT WIDTH-OR-NIL CARD-P)',
`:card-pad-v' (default 0), and `:empty-text'."
  (let* ((count (length events))
         (card-p (etaf-doc-ctx-attr ctx :card))
         (orient (or (etaf-doc-ctx-attr ctx :orientation) 'vertical))
         (horiz (and (eq orient 'horizontal)
                     (> count 0) (<= count 5)
                     (>= (/ (etaf-doc-ctx-available-width ctx) count) 28)))
         (card-pad-v (or (plist-get opts :card-pad-v) 0))
         (body-fn (or (plist-get opts :event-body-fn)
                      (lambda (c ev w framed)
                        (let* ((ec (if w (etaf-doc-ctx-for-node c ev w)
                                     (etaf-doc-ctx-for-node c ev)))
                               (inner (etaf-doc-ctx-child-view ec ev)))
                          (if (and framed inner)
                              (etaf-node 'box
                                         (list :width 'stretch
                                               :background-color (etaf-doc-ctx-surface c 'raised)
                                               :border (etaf-doc-ctx-hairline c)
                                               :padding (list (list 'lh card-pad-v) '(ch 2)))
                                         (list inner))
                            inner))))))
    (cond
     ((and (zerop count) (plist-get opts :empty-text))
      (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                 (list (plist-get opts :empty-text))))
     (horiz
      (etaf-doc-nodes--timeline-horizontal ctx events card-p body-fn))
     (t
      (let* ((list-style (or (etaf-doc-ctx-attr ctx :list-style) 'bullet))
             (inset (if (eq list-style 'none) 5 7))
             (inner-ctx (etaf-doc-ctx-narrow-by ctx inset))
             (props
              (list :list-style list-style
                    :start (max 0 (or (etaf-doc-ctx-attr ctx :start) 1))
                    :items (etaf-doc-nodes--timeline-vertical-items
                            ctx inner-ctx events card-p body-fn))))
        (or (etaf-doc-ctx-component ctx 'timeline props)
            (etaf-doc-nodes--timeline-fallback ctx props)))))))

;;; ---------------------------------------------------------------------------
;;; Stats & Stat Card
;;; ---------------------------------------------------------------------------

(defun etaf-doc-node-stat-card-view (ctx stat &optional opts)
  "Render one 4-quadrant metric card for STAT node in CTX.
OPTS accepts `:simple-when-plain' to render plain metrics via `stat'."
  (let* ((title (or (etaf-doc-ctx-attr ctx :title stat) ""))
         (value (or (etaf-doc-ctx-attr ctx :value stat) ""))
         (trend (etaf-doc-ctx-attr ctx :trend stat))
         (note (etaf-doc-ctx-attr ctx :note stat))
         (accent (etaf-doc-ctx-attr ctx :accent stat))
         (spark (etaf-doc-node-sparkline (etaf-doc-ctx-attr ctx :spark stat)))
         (muted (etaf-doc-ctx-muted ctx)))
    (if (and (plist-get opts :simple-when-plain)
             (not (or trend spark accent note)))
        (let ((props (list :label title :value value :width 'stretch)))
          (or (etaf-doc-ctx-component ctx 'stat props)
              (etaf-node
               'column (list :flex-basis '(ch 0) :flex-grow 1 :width 'stretch
                             :background-color (etaf-doc-ctx-surface ctx 'raised)
                             :border (etaf-doc-ctx-hairline ctx)
                             :padding '((lh 1) (ch 2))
                             :item-gap '(lh 1))
               (list (etaf-node 'text (list :color muted) (list title))
                     (etaf-node 'text (list :color (etaf-doc-ctx-ink ctx)
                                            :font-weight 'bold)
                                (list value))))))
      (let* ((trend-color
              (cond
               ((and trend (string-match-p "\\`[+↑]" (string-trim trend)))
                (etaf-doc-ctx-accent ctx 'success))
               ((and trend (string-match-p "\\`[-↓]" (string-trim trend)))
                (etaf-doc-ctx-accent ctx 'danger))
               (accent (etaf-doc-ctx-accent ctx accent))
               (t muted)))
             (spark-color (etaf-doc-ctx-accent ctx (or accent 'primary)))
             (val-color (if accent (etaf-doc-ctx-accent ctx accent)
                          (etaf-doc-ctx-ink ctx)))
             (inner-w (max 12 (- (etaf-doc-ctx-available-width ctx) 6)))
             (note-inline-p
              (and note (null spark)
                   (<= (+ (string-width value) (string-width note) 2) inner-w))))
        (etaf-node
         'column (list :flex-basis '(ch 0) :flex-grow 1 :width 'stretch
                       :background-color (etaf-doc-ctx-surface ctx 'raised)
                       :border (etaf-doc-ctx-hairline ctx)
                       :padding '((lh 1) (ch 2))
                       :item-gap '(lh 1))
         (delq nil
               (list
                (etaf-node
                 'flex (list :width 'stretch :align-items 'center :column-gap '(ch 1))
                 (delq nil
                       (list
                        (etaf-node 'text (list :color muted) (list title))
                        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                        (when trend
                          (etaf-node 'text (list :color trend-color :font-weight 'bold)
                                     (list trend))))))
                (etaf-node
                 'flex (list :width 'stretch :align-items 'center :column-gap '(ch 1))
                 (delq nil
                       (list
                        (etaf-node 'text (list :color val-color :font-weight 'bold)
                                   (list value))
                        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                        (cond
                         (spark (etaf-node 'text (list :color spark-color) (list spark)))
                         (note-inline-p (etaf-node 'text (list :color muted) (list note)))))))
                (when (and note (not spark) (not note-inline-p))
                  (etaf-node 'box (list :width 'stretch :wrap-mode 'word)
                             (list (etaf-node 'text (list :color muted) (list note))))))))))))

(defun etaf-doc-node-stats-view (ctx stat-nodes &optional opts)
  "Render responsive multi-column `stats' grid for STAT-NODES in CTX."
  (if (and (null stat-nodes) (plist-get opts :empty-text))
      (etaf-node 'column (list :width 'stretch :item-gap '(lh 1))
                 (list (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                                  (list (plist-get opts :empty-text)))))
    (let* ((avail (etaf-doc-ctx-available-width ctx))
           (req (max 1 (or (etaf-doc-ctx-attr ctx :columns) 3)))
           (per (max 1 (min req (max 1 (floor (/ (+ avail 2) 23))))))
           (card-w (max 16 (floor (/ (- avail (* 2 (max 0 (1- per)))) per))))
           (card-ctx (etaf-doc-ctx-narrow ctx card-w))
           (render-card (plist-get opts :render-card-fn)))
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 1))
       (mapcar
        (lambda (row)
          (etaf-node
           'flex (list :width 'stretch :gap '((lh 1) (ch 2)) :align-items 'stretch)
           (mapcar (lambda (stat)
                     (let ((card (if (functionp render-card)
                                     (funcall render-card card-ctx stat)
                                   (etaf-doc-node-stat-card-view card-ctx stat opts))))
                       (etaf-node 'flex
                                  (list :align-items 'stretch
                                        :flex-basis '(ch 0) :flex-grow 1
                                        :width 'stretch :min-width '(ch 0))
                                  (list card))))
                   row)))
        (seq-partition stat-nodes per))))))

;;; ---------------------------------------------------------------------------
;;; Field (API Parameter Card & Booktabs List)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-nodes--field-chip (ctx text variant)
  "Return compact soft-tinted badge chip for TEXT in VARIANT."
  (let ((fill (pcase variant
                ('warning (etaf-doc-ctx-color ctx :warn-soft))
                ('danger (etaf-doc-ctx-color ctx :danger-soft))
                ('info (etaf-doc-ctx-color ctx :accent-soft))
                (_ (etaf-doc-ctx-color ctx :panel2)))))
    (etaf-node 'text
               (list :background-color fill
                     :color (etaf-doc-ctx-ink ctx)
                     :font-weight 'bold)
               (list (format " %s " text)))))

(defun etaf-doc-node-field-card-view (ctx)
  "Render API parameter card View in CTX."
  (let* ((name (etaf-doc-ctx-attr ctx :name))
         (type (etaf-doc-ctx-attr ctx :type))
         (type-link (etaf-doc-ctx-attr ctx :type-link))
         (default (etaf-doc-ctx-attr ctx :default))
         (since (etaf-doc-ctx-attr ctx :since))
         (enum (etaf-doc-ctx-attr ctx :enum))
         (unit (etaf-doc-ctx-attr ctx :unit))
         (fmt (etaf-doc-ctx-attr ctx :format))
         (constraint (etaf-doc-ctx-attr ctx :constraint))
         (required (etaf-doc-ctx-attr ctx :required))
         (deprecated (etaf-doc-ctx-attr ctx :deprecated))
         (experimental (etaf-doc-ctx-attr ctx :experimental))
         (muted (etaf-doc-ctx-muted ctx))
         (chips (delq nil
                      (list (when required
                              (etaf-doc-nodes--field-chip ctx "必填" 'warning))
                            (when deprecated
                              (etaf-doc-nodes--field-chip
                               ctx (if (string-empty-p deprecated) "已弃用"
                                     (format "已弃用 %s" deprecated))
                               'danger))
                            (when experimental
                              (etaf-doc-nodes--field-chip
                               ctx (if (string-empty-p experimental) "实验性"
                                     (format "实验性 %s" experimental))
                               'info)))))
         (name-row (etaf-node 'flex (list :width 'stretch :column-gap '(ch 1))
                              (cons (etaf-node 'text (list :font-weight 'bold) (list name))
                                    chips)))
         (type-node
          (when type
            (if type-link
                (etaf-doc-ctx-leaf-button
                 ctx type (lambda () (etaf-doc-ctx-follow-link ctx type-link))
                 :role 'link :color (etaf-doc-ctx-accent ctx 'primary) :help type-link)
              (etaf-node 'text (list :color (etaf-doc-ctx-accent ctx 'primary))
                         (list type)))))
         (meta-row
          (let ((items (delq nil
                             (list type-node
                                   (when default
                                     (etaf-node 'text (list :color muted)
                                                (list (format "默认 %s" default))))
                                   (when since
                                     (etaf-node 'text (list :color muted)
                                                (list (format "自 %s" since))))))))
            (when items
              (etaf-node 'flex (list :width 'stretch :column-gap '(ch 2)) items))))
         (extras (delq nil
                       (list (when enum
                               (format "可选值 %s"
                                       (string-join (split-string enum "[|,]" t "[ \t]+") " / ")))
                             (when unit (format "单位 %s" unit))
                             (when fmt (format "格式 %s" fmt))
                             (when constraint (format "约束 %s" constraint)))))
         (extra-row (when extras
                      (etaf-node 'text (list :color muted)
                                 (list (string-join extras "    ")))))
         (body (when (etaf-doc-ctx-children ctx)
                 (etaf-doc-ctx-content (etaf-doc-ctx-narrow-by ctx 3))))
         (blank (etaf-node 'text nil (list " "))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0)
                   :padding-inline '(ch 1)
                   :border-left (etaf-doc-ctx-hairline ctx))
     (delq nil (list name-row meta-row
                     (when body blank) body
                     (when (and body extra-row) blank)
                     extra-row)))))

(defun etaf-doc-node-field-list-view (ctx pairs)
  "Render booktabs key-value list PAIRS `((LABEL . VALUE) ...)' in CTX."
  (let* ((sep (if (eq (etaf-doc-ctx-attr ctx :separator) 'none) "  " "："))
         (width (or (etaf-doc-ctx-attr ctx :label-width)
                    (list 'ch (+ (string-width sep)
                                 (max 2 (apply #'max 2
                                               (mapcar (lambda (p) (string-width (car p)))
                                                       pairs)))))))
         (muted (etaf-doc-ctx-muted ctx))
         (line (etaf-doc-ctx-hairline ctx)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (mapcar
      (lambda (pair)
        (etaf-node 'flex
                   (list :width 'stretch :gap '((lh 0) (ch 0))
                         :padding '((lh 0) (ch 1))
                         :border-bottom line)
                   (list (etaf-node 'box
                                    (list :width width :flex-shrink 0
                                          :text-align 'right :color muted)
                                    (list (etaf-node 'text nil (list (concat (car pair) sep)))))
                         (etaf-node 'box
                                    (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'word)
                                    (list (etaf-node 'text nil (list (cdr pair))))))))
      pairs))))

;;; ---------------------------------------------------------------------------
;;; File Tree & Chat
;;; ---------------------------------------------------------------------------

(defun etaf-doc-node-file-tree-entry-info (text &optional strong-p)
  "Parse `(NAME COMMENT DIFF FOCUS)' from file-tree entry TEXT and STRONG-P."
  (let ((s (string-trim (or text "")))
        (comment nil)
        (diff nil)
        (focus (and strong-p t)))
    (when (string-match "\\`\\(.+?\\)[ \t]+#[ \t]+\\(.+\\)\\'" s)
      (setq comment (match-string 2 s)
            s (string-trim (match-string 1 s))))
    (when (string-match "\\`\\(++\\|--\\)[ \t]*\\(.+\\)\\'" s)
      (setq diff (if (equal (match-string 1 s) "++") 'add 'remove)
            s (string-trim (match-string 2 s))))
    (when (string-match "\\`\\*\\{1,2\\}\\(.+?\\)\\*\\{1,2\\}\\'" s)
      (setq focus t
            s (match-string 1 s)))
    (list s comment diff focus)))

(defun etaf-doc-nodes--file-tree-label (ctx name rel-path dir-p diff focus
                                            collapsible collapsed clickable
                                            mono on-open-file)
  "Build label View for one file-tree row."
  (let* ((diff-ink (pcase diff
                     ('add (etaf-doc-ctx-accent ctx 'success))
                     ('remove (etaf-doc-ctx-accent ctx 'danger))))
         (hover (etaf-doc-ctx-hover-fill ctx 'soft))
         (fold-key (cons 'tree-fold rel-path)))
    (cond
     ((and collapsible dir-p)
      (etaf-node 'text
                 (append
                  (list :font-family mono
                        :color (or diff-ink (etaf-doc-ctx-accent ctx 'primary))
                        :font-weight 'bold
                        :role 'button :tab-index 0 :pointer 'hand
                        :help-echo (if collapsed "展开目录" "折叠目录")
                        :on-press (lambda ()
                                    (etaf-doc-ctx-set-state ctx fold-key (not collapsed))))
                  (when hover (list :hover-style (list :background-color hover))))
                 (list (concat (if collapsed "▸ " "▾ ") name))))
     ((and clickable (not dir-p))
      (etaf-node 'text
                 (append
                  (list :font-family mono
                        :color (or diff-ink (etaf-doc-ctx-accent ctx 'primary))
                        :font-weight (and focus 'bold)
                        :role 'link :tab-index 0 :pointer 'hand
                        :help-echo (format "打开 %s" rel-path)
                        :on-press (lambda ()
                                    (if (functionp on-open-file)
                                        (funcall on-open-file rel-path)
                                      (etaf-doc-ctx-follow-link ctx (concat "file:" rel-path)))))
                  (when hover (list :hover-style (list :background-color hover))))
                 (list name)))
     (t
      (etaf-node 'text
                 (list :font-family mono
                       :color (or diff-ink
                                  (if (or focus dir-p) (etaf-doc-ctx-ink ctx)
                                    (etaf-doc-ctx-muted ctx)))
                       :font-weight (when (or focus dir-p) 'bold))
                 (list name))))))

(defun etaf-doc-nodes--file-tree-row-view (guide label comment mono faint muted)
  "Build one flex row View for a file-tree entry."
  (etaf-node
   'flex (list :width 'stretch)
   (delq nil
         (list
          (unless (string-empty-p guide)
            (etaf-node 'text (list :font-family mono :color faint) (list guide)))
          label
          (when comment
            (etaf-node 'box
                       (list :flex-basis '(ch 0) :flex-grow 1
                             :padding-left '(ch 2) :wrap-mode 'word)
                       (list (etaf-node 'text (list :color muted)
                                        (list (concat "# " comment))))))))))

(defun etaf-doc-nodes--file-tree-rows (ctx nodes prefix path-prefix opts root-level)
  "Build recursive row Views for file-tree NODES."
  (let* ((count (length nodes))
         (single-root (and root-level (plist-get opts :collapse-single-root)
                           (= count 1) (plist-get (car nodes) :children)))
         (lines (plist-get opts :lines))
         (collapsible (plist-get opts :collapsible))
         (clickable (plist-get opts :clickable))
         (on-open-file (plist-get opts :on-open-file))
         (mono (etaf-doc-ctx-mono ctx))
         (faint (etaf-doc-ctx-faint ctx))
         (muted (etaf-doc-ctx-muted ctx))
         (rows nil))
    (cl-loop for node in nodes
             for idx from 0
             for last = (= idx (1- count))
             do (let* ((info (etaf-doc-node-file-tree-entry-info
                              (plist-get node :text) (plist-get node :strong)))
                       (name (nth 0 info))
                       (comment (nth 1 info))
                       (diff (nth 2 info))
                       (focus (nth 3 info))
                       (kids (plist-get node :children))
                       (dir-p (or (and kids t) (string-suffix-p "/" name)))
                       (clean-name (string-remove-suffix "/" name))
                       (rel-path (if (and path-prefix (not (string-empty-p path-prefix)))
                                     (concat path-prefix "/" clean-name)
                                   clean-name))
                       (collapsed (and collapsible dir-p
                                       (etaf-doc-ctx-state ctx (cons 'tree-fold rel-path) nil)))
                       (guide (cond
                               (single-root "")
                               (lines (concat prefix (if last "└─ " "├─ ")))
                               (t prefix)))
                       (next-prefix (cond
                                     (single-root "")
                                     (lines (concat prefix (if last "   " "│  ")))
                                     (t (concat prefix "  "))))
                       (label (etaf-doc-nodes--file-tree-label
                               ctx name rel-path dir-p diff focus
                               collapsible collapsed clickable mono on-open-file)))
                  (push (etaf-doc-nodes--file-tree-row-view
                         guide label comment mono faint muted)
                        rows)
                  (when (and kids (not collapsed))
                    (dolist (r (etaf-doc-nodes--file-tree-rows
                                ctx kids next-prefix rel-path opts nil))
                      (push r rows)))))
    (nreverse rows)))

(defun etaf-doc-node-file-tree-view (ctx nodes &optional opts)
  "Render framed `file-tree' View for forest NODES in CTX.
Each node in NODES is `(:text STR :strong BOOL :children LIST)'."
  (let* ((title (etaf-doc-ctx-attr ctx :title))
         (full-opts (append (list :lines (etaf-doc-ctx-attr ctx :lines)
                                  :collapsible (etaf-doc-ctx-attr ctx :collapsible)
                                  :clickable (etaf-doc-ctx-attr ctx :clickable))
                            opts))
         (rows (etaf-doc-nodes--file-tree-rows ctx nodes "" "" full-opts t)))
    (etaf-node
     'box (list :width 'stretch :translate 'no
                :padding '((lh 1) (ch 2))
                :background-color (etaf-doc-ctx-surface ctx 'raised)
                :border (etaf-doc-ctx-hairline ctx))
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (append
        (when title
          (delq nil
                (list (etaf-node 'text (list :font-weight 'bold) (list title))
                      (when (plist-get opts :title-gap)
                        (etaf-node 'text nil (list " "))))))
        rows))))))

(defun etaf-doc-nodes--chat-item-view (ctx item framed muted accent border-col)
  "Render one chat ITEM (date divider or message) in CTX."
  (if (eq (plist-get item :kind) 'date)
      (etaf-node 'box (list :width 'stretch :text-align 'center)
                 (list (etaf-node 'text (list :color muted)
                                  (list (plist-get item :text)))))
    (let ((name (plist-get item :name))
          (self (plist-get item :self))
          (body (plist-get item :view)))
      (etaf-node
       'box
       (append
        (list :width 'stretch :text-align (if self 'right 'left))
        (when framed
          (if self
              (list :background-color (etaf-doc-ctx-surface ctx 'raised)
                    :border-right (list '(px 2) 'solid accent)
                    :padding '((lh 0) (ch 2)))
            (list :border-left (list '(px 2) 'solid border-col)
                  :padding-left '(ch 2)))))
       (list
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0))
         (delq nil
               (list (when name
                       (etaf-node 'text (list :color muted :font-weight 'bold)
                                  (list name)))
                     body))))))))

(defun etaf-doc-node-chat-view (ctx items &optional opts)
  "Render `chat' conversation View for ITEMS in CTX.
Each item is a date or message plist (`:kind', `:text' or `:name' `:view')."
  (let* ((title (etaf-doc-ctx-attr ctx :title))
         (muted (etaf-doc-ctx-muted ctx))
         (accent (etaf-doc-ctx-accent ctx 'primary))
         (border-col (or (etaf-doc-ctx-color ctx :border) muted))
         (framed (plist-get opts :accent-border)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (delq nil
           (list
            (when title
              (etaf-node 'box (list :width 'stretch :padding-bottom '(lh 1))
                         (list (etaf-node 'text (list :font-weight 'bold) (list title)))))
            (etaf-node
             'column (list :width 'stretch :item-gap '(lh 1))
             (mapcar (lambda (item)
                       (etaf-doc-nodes--chat-item-view
                        ctx item framed muted accent border-col))
                     items)))))))

(provide 'etaf-doc-nodes-collections)
;;; etaf-doc-nodes-collections.el ends here
