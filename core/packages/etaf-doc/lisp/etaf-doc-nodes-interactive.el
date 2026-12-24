;;; etaf-doc-nodes-interactive.el --- Shared interactive & site container views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared interactive and site-showcase container views used by both `etaf-md'
;; and `etaf-org': `tabs', `code-tabs', `tab-panel', `accordion', `swiper',
;; `code-tree', `home-box', `link-card' and `qrcode'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-typeset-figure)
(require 'etaf-doc-components)
(require 'etaf-doc-ctx)

;;; ---------------------------------------------------------------------------
;;; Tabs, Code-Tabs & Tab-Panel
;;; ---------------------------------------------------------------------------

(defun etaf-doc-nodes--tabs-strip-fallback (ctx props)
  "Render headless horizontal `tabs' strip View in CTX from PROPS."
  (let* ((items (plist-get props :items))
         (active (plist-get props :active))
         (on-change (plist-get props :on-change))
         (ink (etaf-doc-ctx-ink ctx))
         (muted (etaf-doc-ctx-muted ctx))
         (accent-soft (or (etaf-doc-ctx-color ctx :accent-soft)
                          (etaf-doc-ctx-surface ctx 'raised)))
         (hover (etaf-doc-ctx-hover-fill ctx 'soft))
         (line (etaf-doc-ctx-hairline ctx))
         (total (length items)))
    (etaf-node
     'flex (list :width 'stretch :role 'tablist :focus-group 'horizontal)
     (cl-loop
      for item in items
      for idx from 0
      for key = (plist-get item :key)
      for label = (or (plist-get item :label) "")
      for ref = (plist-get item :ref)
      for selected = (equal key active)
      collect
      (etaf-node
       'box
       (append
        (list :role 'tab :tab-index 0
              :aria-selected (when selected t)
              :aria-label label
              :color (if selected ink muted)
              :background-color (when selected accent-soft)
              :font-weight (when selected 'bold)
              :padding '((lh 0) (ch 2))
              :border-right (when (< idx (1- total)) line)
              :pointer (unless selected 'hand)
              :on-press (lambda ()
                          (when (functionp on-change)
                            (funcall on-change key))))
        (when ref (list :ref ref))
        (when (and (not selected) hover)
          (list :hover-style (list :background-color hover))))
       (list (etaf-node 'text nil (list label))))))))

(defun etaf-doc-nodes--edge-tabs-fallback (ctx props children)
  "Render headless `edge-tabs' View in CTX from PROPS and CHILDREN."
  (let* ((items (plist-get props :items))
         (active (plist-get props :active))
         (on-change (plist-get props :on-change))
         (accent (or (plist-get props :accent) (etaf-doc-ctx-accent ctx 'primary)))
         (border-col (or (plist-get props :accent)
                         (etaf-doc-ctx-color ctx :border "#d1d9e0")))
         (surface (or (etaf-doc-ctx-surface ctx 'raised) "#f6f8fa"))
         (muted (etaf-doc-ctx-muted ctx))
         (hover (etaf-doc-ctx-hover-fill ctx 'soft))
         (mtop (plist-get props :margin-top)))
    (etaf-node
     'box
     (append
      (list :width (or (plist-get props :width) 'stretch)
            :border (list '(px 1) 'solid border-col)
            :background-color surface)
      (when mtop (list :margin-top mtop)))
     (list
      (etaf-node
       'flex (list :width 'stretch :role 'tablist :focus-group 'horizontal)
       (mapcar
        (lambda (item)
          (let* ((key (plist-get item :key))
                 (label (or (plist-get item :label) ""))
                 (selected (equal key active)))
            (etaf-node
             'box
             (append
              (list :role 'tab :tab-index 0
                    :aria-selected (when selected t)
                    :aria-label label
                    :color (if selected (etaf-color-legible surface accent) muted)
                    :background-color (when selected accent)
                    :font-weight (when selected 'bold)
                    :padding-inline '(ch 1)
                    :pointer (unless selected 'hand)
                    :on-press (lambda ()
                                (when (functionp on-change)
                                  (funcall on-change key))))
              (when (and (not selected) hover)
                (list :hover-style (list :background-color hover))))
             (list (etaf-node 'text nil (list label))))))
        items))
      (etaf-node 'box (list :width 'stretch :padding '((lh 1) (ch 0)))
                 children)))))

(defun etaf-doc-node-tabs-view (ctx tabs &optional opts)
  "Render `tabs', `code-tabs' or `tab-panel' View for TABS in CTX.
OPTS accepts `:state-key' (default `:active'), `:label-fn', `:body-fn',
`:flush-body', `:edge-p', `:margin-top', `:empty-text'."
  (let* ((count (length tabs))
         (state-key (or (plist-get opts :state-key) :active))
         (edge-p (plist-get opts :edge-p))
         (flush-body (plist-get opts :flush-body))
         (label-fn (plist-get opts :label-fn))
         (body-fn (plist-get opts :body-fn)))
    (if (and (zerop count) (plist-get opts :empty-text))
        (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                   (list (plist-get opts :empty-text)))
      (let* ((initial (or (cl-position-if
                           (lambda (tb) (etaf-doc-ctx-attr ctx :selected tb))
                           tabs)
                          0))
             (raw-active (etaf-doc-ctx-state ctx state-key initial))
             (active (if (and (integerp raw-active) (>= raw-active 0) (< raw-active count))
                         raw-active
                       (min initial (max 0 (1- count)))))
             (selected (nth active tabs))
             (items (cl-loop for tb in tabs for i from 0
                             collect (list :key i
                                           :label (if (functionp label-fn)
                                                      (funcall label-fn tb i count)
                                                    (or (etaf-doc-ctx-attr ctx :title tb)
                                                        (format "标签 %d" (1+ i)))))))
             (pad-h (if flush-body 0 2))
             (declared-width (when edge-p (etaf-doc-ctx-attr ctx :width)))
             (inner-ctx (etaf-doc-ctx-narrow-by
                         ctx (if edge-p 4 (etaf-doc-ctx-chrome-inset pad-h))
                         declared-width))
             (body (when selected
                     (if (functionp body-fn)
                         (funcall body-fn inner-ctx selected)
                       (etaf-doc-ctx-child-view inner-ctx selected)))))
        (if edge-p
            (let* ((accent (etaf-doc-ctx-attr ctx :accent))
                   (accent-col (unless (or (null accent) (eq accent 'neutral))
                                 (etaf-doc-ctx-accent ctx accent)))
                   (mtop (plist-get opts :margin-top))
                   (edge-props
                    (append
                     (list :items items :active active :accent accent-col
                           :width (or declared-width 'stretch)
                           :on-change (lambda (key) (etaf-doc-ctx-set-state ctx state-key key)))
                     (when mtop (list :margin-top mtop))))
                   (edge-children
                    (when body
                      (list (etaf-node 'box
                                       (append (list :key (format "tab-panel-page-%d" active)
                                                     :width 'stretch)
                                               (when (plist-get opts :edge-body-pad)
                                                 (list :padding (plist-get opts :edge-body-pad))))
                                       (list body))))))
              (or (etaf-doc-ctx-component ctx 'edge-tabs edge-props edge-children)
                  (etaf-doc-nodes--edge-tabs-fallback ctx edge-props edge-children)))
          (let* ((tab-props
                  (list :items items :active active :framed nil
                        :on-change (lambda (key) (etaf-doc-ctx-set-state ctx state-key key))))
                 (tab-strip
                  (or (etaf-doc-ctx-component ctx 'tabs tab-props)
                      (etaf-doc-nodes--tabs-strip-fallback ctx tab-props))))
            (etaf-node
             'column
             (list :width 'stretch :item-gap '(lh 0)
                   :border (etaf-doc-ctx-hairline ctx)
                   :background-color (when flush-body (etaf-doc-ctx-surface ctx 'raised)))
             (list
              tab-strip
              (etaf-node 'box
                         (list :key (format "tab-page-%d" active)
                               :width 'stretch
                               :padding (list (list 'lh (if flush-body 0 1)) (list 'ch pad-h))
                               :border-top (etaf-doc-ctx-hairline ctx))
                         (when body (list body)))))))))))

;;; ---------------------------------------------------------------------------
;;; Accordion & Swiper
;;; ---------------------------------------------------------------------------

(defun etaf-doc-node-accordion-view (ctx raw-items &optional opts)
  "Render `accordion' View for RAW-ITEMS in CTX.
OPTS accepts `:ref-prefix', `:has-body-fn', `:body-fn', `:inset'."
  (let* ((items (seq-sort-by
                 (lambda (c) (or (etaf-doc-ctx-attr ctx :index c) most-positive-fixnum))
                 #'< raw-items))
         (count (length items)))
    (if (zerop count)
        (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx)) '("（空折叠组）"))
      (let* ((all (number-sequence 0 (1- count)))
             (expand (etaf-doc-ctx-attr ctx :expand))
             (multiple (or expand (not (etaf-doc-ctx-attr ctx :accordion))))
             (raw-default (if expand all
                            (seq-filter (lambda (i) (etaf-doc-ctx-attr ctx :open (nth i items)))
                                        all)))
             (default-open (if (and (not multiple) (cdr raw-default))
                               (list (car raw-default))
                             raw-default))
             (stored (etaf-doc-ctx-state ctx :open default-open))
             (valid-open (seq-filter (lambda (k) (and (integerp k) (>= k 0) (< k count)))
                                     (if (listp stored) stored nil)))
             (open (if (and (not multiple) (cdr valid-open))
                       (list (car valid-open))
                     valid-open))
             (prefix (or (plist-get opts :ref-prefix) "etaf-doc-accordion"))
             (ident (or (etaf-doc-ctx-identity ctx) (sxhash items)))
             (inner-ctx (etaf-doc-ctx-narrow-by ctx (or (plist-get opts :inset) 6)))
             (has-body-fn (plist-get opts :has-body-fn))
             (body-fn (plist-get opts :body-fn))
             (props
              (list :items
                    (cl-loop for item in items for idx from 0
                             collect
                             (let* ((it item)
                                    (has-body (if (functionp has-body-fn)
                                                  (funcall has-body-fn it)
                                                (and (etaf-doc-ctx-children ctx it) t))))
                               (list :key idx
                                     :ref (intern (format "%s-%s-%d" prefix ident idx))
                                     :label (or (etaf-doc-ctx-attr ctx :title it)
                                                (format "项目 %d" (1+ idx)))
                                     :content (if has-body
                                                  (lambda ()
                                                    (if (functionp body-fn)
                                                        (funcall body-fn inner-ctx it)
                                                      (etaf-doc-ctx-child-view inner-ctx it)))
                                                ""))))
                    :open open
                    :multiple multiple
                    :on-toggle (lambda (next) (etaf-doc-ctx-set-state ctx :open next)))))
        (or (etaf-doc-ctx-component ctx 'accordion props)
            (etaf-doc-components-accordion-fallback
             props (etaf-doc-ctx-palette ctx) (etaf-doc-ctx-hover-p ctx)))))))

(defun etaf-doc-node-swiper-view (ctx slides &optional opts)
  "Render `swiper' carousel View for SLIDES in CTX.
OPTS accepts `:state-key' (default `:active'), `:slide-body-fn', `:empty-text'."
  (let ((count (length slides))
        (state-key (or (plist-get opts :state-key) :active)))
    (if (and (zerop count) (plist-get opts :empty-text))
        (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                   (list (plist-get opts :empty-text)))
      (let* ((initial (or (cl-position-if
                           (lambda (s) (etaf-doc-ctx-attr ctx :selected s))
                           slides)
                          0))
             (raw (or (etaf-doc-ctx-state ctx state-key initial) 0))
             (active (min (max 0 raw) (max 0 (1- count))))
             (slide (nth active slides))
             (inner-ctx (etaf-doc-ctx-narrow-by ctx (etaf-doc-ctx-chrome-inset 2)))
             (body-fn (plist-get opts :slide-body-fn))
             (body (when slide
                     (if (functionp body-fn)
                         (funcall body-fn inner-ctx slide)
                       (etaf-doc-ctx-child-view inner-ctx slide)))))
        (let* ((tab-props
                (list :items
                      (cl-loop for s in slides for i from 0
                               collect (list :key i
                                             :label (or (etaf-doc-ctx-attr ctx :title s)
                                                        (format "%d/%d" (1+ i) count))))
                      :active active
                      :framed nil
                      :on-change (lambda (key) (etaf-doc-ctx-set-state ctx state-key key))))
               (tab-strip (or (etaf-doc-ctx-component ctx 'tabs tab-props)
                              (etaf-doc-nodes--tabs-strip-fallback ctx tab-props))))
          (etaf-node
           'column (list :width 'stretch :item-gap '(lh 0)
                         :border (etaf-doc-ctx-hairline ctx))
           (list
            tab-strip
            (etaf-node 'box
                       (list :key (format "swiper-slide-%d" active)
                             :width 'stretch
                             :background-color (etaf-doc-ctx-surface ctx 'sunken)
                             :border-top (etaf-doc-ctx-hairline ctx)
                             :padding '((lh 1) (ch 2)))
                       (when body (list body))))))))))

;;; ---------------------------------------------------------------------------
;;; Code Tree
;;; ---------------------------------------------------------------------------

(defun etaf-doc-nodes--code-tree-rows (files)
  "Group FILES entries into `(dir . DIR)' and `(file . (IDX . NAME))' rows."
  (let ((rows nil) (last 'none))
    (cl-loop for f in files for idx from 0 do
             (let* ((path (or (plist-get f :path) ""))
                    (dir (file-name-directory path))
                    (name (file-name-nondirectory path)))
               (when (and dir (not (equal dir last)))
                 (push (cons 'dir dir) rows)
                 (setq last dir))
               (push (cons 'file (cons idx name)) rows)))
    (nreverse rows)))

(defun etaf-doc-nodes--code-tree-nav-rows (ctx rows active state-key)
  "Build left-pane file/directory navigation Views for ROWS."
  (let ((accent (etaf-doc-ctx-accent ctx 'primary))
        (accent-soft (or (etaf-doc-ctx-color ctx :accent-soft)
                         (etaf-doc-ctx-surface ctx 'sunken)))
        (muted (etaf-doc-ctx-muted ctx))
        (faint (etaf-doc-ctx-faint ctx)))
    (mapcar
     (lambda (row)
       (if (eq (car row) 'dir)
           (etaf-node 'box (list :width 'stretch :height '(lh 1) :padding-inline '(ch 1))
                      (list (etaf-node 'text (list :color faint) (list (cdr row)))))
         (let* ((idx (cadr row))
                (name (cddr row))
                (chosen (= idx active))
                (hover (unless chosen (etaf-doc-ctx-hover-fill ctx 'soft))))
           (etaf-node
            'box (list :width 'stretch :height '(lh 1) :padding-inline '(ch 2))
            (list
             (etaf-node 'text
                        (append
                         (list :background-color (when chosen accent-soft)
                               :color (if chosen accent muted)
                               :font-weight (when chosen 'bold)
                               :role 'button :tab-index 0
                               :pointer (unless chosen 'hand)
                               :on-press (lambda () (etaf-doc-ctx-set-state ctx state-key idx)))
                         (when hover (list :hover-style (list :background-color hover))))
                        (list name)))))))
     rows)))

(defun etaf-doc-nodes--code-tree-scroll-box (code-view scroll-h scroll-ref)
  "Wrap CODE-VIEW in a scrollable box of SCROLL-H lines when SCROLL-H is set."
  (if scroll-h
      (etaf-node
       'box
       (list :width 'stretch
             :height (list 'lh scroll-h)
             :min-height (list 'lh scroll-h)
             :max-height (list 'lh scroll-h)
             :overflow 'scroll
             :wrap-mode 'word
             :tab-index 0
             :ref scroll-ref
             :padding-inline '(ch 1)
             :on-scroll (lambda (_offset) nil)
             :on-direction
             (lambda (direction)
               (pcase direction
                 ((or 'up 'down)
                  (let ((rt (etaf-runtime-for-buffer (current-buffer)))
                        (delta (if (eq direction 'up) -1 1)))
                    (when rt
                      (if (eq (etaf-focused-host-ref rt) scroll-ref)
                          (etaf-scroll-to rt scroll-ref
                                          (+ (etaf-scroll-offset rt scroll-ref) delta))
                        (etaf-scroll-viewport rt delta))))
                  'handled)
                 (_ 'release)))
             :aria-label "代码，滚动查看")
       (when code-view (list code-view)))
    (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 0)))
               (when code-view (list code-view)))))

(defun etaf-doc-nodes--code-tree-layout (ctx nav-views code-pane nav-w total-h
                                             responsive wide)
  "Compose the navigation list and code pane for `code-tree'."
  (let ((line (etaf-doc-ctx-hairline ctx))
        (raised (etaf-doc-ctx-surface ctx 'raised))
        (hprops (when total-h
                  (list :height (list 'lh total-h)
                        :min-height (list 'lh total-h)
                        :max-height (list 'lh total-h)))))
    (cond
     ((not responsive)
      (etaf-node
       'row (list :width 'stretch :item-gap '(ch 1))
       (list
        (etaf-node 'box
                   (append (list :width (list 'ch nav-w) :flex-shrink 0 :border line
                                 :background-color raised :padding '((lh 1) (ch 1)))
                           hprops)
                   (list (etaf-node 'column
                                    (list :width 'stretch :cross-align 'stretch :item-gap '(lh 0))
                                    nav-views)))
        code-pane)))
     (wide
      (etaf-node
       'flex (list :width 'stretch :align-items 'stretch :translate 'no :border line)
       (list
        (etaf-node 'box
                   (append (list :width (list 'ch nav-w) :flex-shrink 0 :border-right line
                                 :background-color raised :padding '((lh 1) (ch 1)))
                           hprops)
                   (list (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) nav-views)))
        code-pane)))
     (t
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0) :translate 'no :border line)
       (list
        (etaf-node 'box (list :width 'stretch :border-bottom line
                              :background-color raised :padding '((lh 0) (ch 1)))
                   (list (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) nav-views)))
        code-pane))))))

(defun etaf-doc-node-code-tree-view (ctx files &optional opts)
  "Render split file-list + code-pane `code-tree' View for FILES in CTX.
Each element of FILES is `(:path STR :lang STR :code-view-fn (fn PANE-W))'."
  (let* ((count (length files))
         (state-key (or (plist-get opts :state-key) :active)))
    (if (zerop count)
        (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx)) '("（空代码树）"))
      (let* ((active (min (max 0 (or (etaf-doc-ctx-state ctx state-key 0) 0))
                          (max 0 (1- count))))
             (selected (nth active files))
             (rows (etaf-doc-nodes--code-tree-rows files))
             (avail (etaf-doc-ctx-available-width ctx))
             (responsive (plist-get opts :responsive-narrow))
             (wide (or (not responsive) (>= avail 76)))
             (nav-min (if responsive 16 14))
             (nav-w (min (max nav-min (floor (* avail 0.34)))
                         (max nav-min
                              (+ 6 (apply #'max 10
                                          (mapcar (lambda (r)
                                                    (if (eq (car r) 'dir)
                                                        (string-width (cdr r))
                                                      (+ 2 (string-width (cddr r)))))
                                                  rows))))))
             (pane-w (if wide (max 24 (- avail nav-w 3)) avail))
             (req-h (or (etaf-doc-ctx-attr ctx :height) (plist-get opts :default-height)))
             (scroll-h (when (and (integerp req-h) (> req-h 0)) (max 4 req-h)))
             (total-h (when scroll-h (+ scroll-h 2)))
             (scroll-ref (when scroll-h
                           (or (plist-get opts :scroll-ref)
                               (intern (format "etaf-doc-code-tree-scroll-%s"
                                               (or (etaf-doc-ctx-identity ctx)
                                                   (sxhash files)))))))
             (code-view (when-let* ((fn (plist-get selected :code-view-fn)))
                          (funcall fn pane-w)))
             (nav-views (etaf-doc-nodes--code-tree-nav-rows ctx rows active state-key))
             (line (etaf-doc-ctx-hairline ctx))
             (code-bg (or (etaf-doc-ctx-color ctx :code-bg)
                          (etaf-doc-ctx-surface ctx 'raised)))
             (header-left (if (plist-get opts :header-shows-path)
                              (or (plist-get selected :path) "")
                            (or (plist-get selected :lang) "")))
             (header-right (when (plist-get opts :header-shows-path)
                             (plist-get selected :lang)))
             (code-pane
              (etaf-node
               'column
               (append
                (list :width 'stretch :item-gap '(lh 0) :background-color code-bg)
                (when (not responsive) (list :border line))
                (when total-h (list :height (list 'lh total-h)
                                    :min-height (list 'lh total-h)
                                    :max-height (list 'lh total-h)))
                (when (and responsive wide)
                  '(:flex-basis (ch 0) :flex-grow 1 :min-width (ch 0))))
               (list
                (etaf-node 'flex
                           (list :width 'stretch :height '(lh 1) :align-items 'center
                                 :border-bottom line :padding-inline '(ch 2))
                           (delq nil
                                 (list (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                                                  (list header-left))
                                       (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                                       (when header-right
                                         (etaf-node 'text (list :color (etaf-doc-ctx-faint ctx))
                                                    (list header-right))))))
                (etaf-doc-nodes--code-tree-scroll-box code-view scroll-h scroll-ref)))))
        (etaf-doc-nodes--code-tree-layout
         ctx nav-views code-pane nav-w total-h responsive wide)))))

;;; ---------------------------------------------------------------------------
;;; Site Showcase: home-box, link-card, qrcode
;;; ---------------------------------------------------------------------------

(defun etaf-doc-node-home-box-view (ctx &optional opts)
  "Render `home-box' hero View in CTX with optional OPTS (`:cta-text')."
  (let* ((title (etaf-doc-ctx-attr ctx :title))
         (desc (etaf-doc-ctx-attr ctx :description))
         (href (etaf-doc-ctx-attr ctx :href))
         (accent (or (etaf-doc-ctx-attr ctx :accent) 'primary))
         (surface (or (etaf-doc-ctx-surface ctx (or (etaf-doc-ctx-attr ctx :background) 'raised))
                      (etaf-doc-ctx-surface ctx 'raised)))
         (cta (or (plist-get opts :cta-text) (and href (format "→ %s" href))))
         (inner-ctx (etaf-doc-ctx-narrow-by ctx (etaf-doc-ctx-chrome-inset 3)))
         (body (etaf-doc-ctx-content inner-ctx)))
    (etaf-node
     'box (list :width 'stretch :background-color surface
                :border (etaf-doc-ctx-hairline ctx)
                :padding '((lh 1) (ch 3)))
     (list
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0))
       (delq nil
             (list
              (when title
                (etaf-node 'text (list :color (etaf-doc-ctx-accent ctx accent)
                                       :font-weight 'bold)
                           (list title)))
              (when desc
                (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx)) (list desc)))
              (when href
                (etaf-doc-ctx-leaf-button
                 ctx cta (lambda () (etaf-doc-ctx-follow-link ctx href))
                 :role 'link :color (etaf-doc-ctx-accent ctx accent)
                 :bold t :help href))
              (when (and body (or title desc href))
                (etaf-node 'text (list :color (etaf-doc-ctx-faint ctx)) (list " ")))
              body)))))))

(defun etaf-doc-node-link-card-view (ctx &optional opts)
  "Render clickable `link-card' View in CTX with optional OPTS."
  (let* ((href (etaf-doc-ctx-attr ctx :href))
         (title (etaf-doc-ctx-attr ctx :title))
         (desc (etaf-doc-ctx-attr ctx :description))
         (cta (or (plist-get opts :cta-text) (format "→ %s" href)))
         (card-tab (if (plist-member opts :card-tab-index)
                       (plist-get opts :card-tab-index)
                     0)))
    (etaf-node
     'column
     (append
      (list :width 'stretch :item-gap '(lh 0)
            :background-color (etaf-doc-ctx-surface ctx 'raised)
            :border (etaf-doc-ctx-hairline ctx)
            :padding '((lh 1) (ch 2))
            :tab-index card-tab
            :pointer 'hand
            :on-press (lambda () (etaf-doc-ctx-follow-link ctx href)))
      (when (eql card-tab 0) (list :role 'link)))
     (delq nil
           (list
            (etaf-node 'text (list :font-weight 'bold) (list title))
            (etaf-node 'text nil (list " "))
            (when desc
              (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx)) (list desc)))
            (etaf-doc-ctx-leaf-button
             ctx cta (lambda () (etaf-doc-ctx-follow-link ctx href))
             :role 'link :bold nil :help href))))))

(defun etaf-doc-node-image-card-view (ctx &optional opts)
  "Render an `image-card' showcase card View in CTX with optional OPTS.
OPTS accepts `:image-view', `:image-path', `:pixels', `:max-rows',
`:cell-metrics', `:on-open-image', `:columns', `:hug-image-p',
`:link-title-p' and `:fallback-text'."
  (let* ((src (etaf-doc-ctx-attr ctx :src))
         (title (etaf-doc-ctx-attr ctx :title))
         (desc (etaf-doc-ctx-attr ctx :description))
         (href (etaf-doc-ctx-attr ctx :href))
         (width-attr (etaf-doc-ctx-attr ctx :width))
         (avail (min (if (numberp width-attr) (max 12 (round width-attr)) 46)
                     (max 20 (- (etaf-doc-ctx-available-width ctx) 4))))
         (img-path (plist-get opts :image-path))
         (has-path (and (stringp img-path) (file-exists-p img-path)))
         (max-rows (or (plist-get opts :max-rows) 14))
         (grid (when has-path
                 (etaf-doc-typeset-grid-for-pixels
                  (or (plist-get opts :pixels)
                      (etaf-doc-typeset-image-pixels img-path))
                  avail max-rows (plist-get opts :cell-metrics))))
         (cols (or (plist-get opts :columns) (and grid (car grid)) avail))
         (hug-p (plist-get opts :hug-image-p))
         (link-title-p (plist-get opts :link-title-p))
         (open-img (plist-get opts :on-open-image))
         (pic-view
          (cond
           ((plist-get opts :image-view))
           (has-path
            (etaf-node
             'column (list :width 'stretch :cross-align 'center)
             (list (etaf-node
                    'image
                    (append
                     (list :src img-path :columns (car grid)
                           :rows (cdr grid) :adapter 'auto)
                     (when (or href (functionp open-img))
                       (list :role 'button :tab-index 0 :pointer 'hand
                             :help-echo (or href "点击放大查看")
                             :on-press (lambda ()
                                         (if href
                                             (etaf-doc-ctx-follow-link ctx href)
                                           (funcall open-img img-path))))))
                    nil))))
           (t
            (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx))
                       (list (or (plist-get opts :fallback-text)
                                 (format "图片：%s" (or src ""))))))))
         (outer-w (cond (hug-p (list 'ch (+ cols 4)))
                        ((consp width-attr) width-attr)
                        (t 'stretch)))
         (body-w (if hug-p (list 'ch cols) 'stretch))
         (title-node
          (when title
            (if (and href link-title-p)
                (etaf-doc-ctx-leaf-button
                 ctx title (lambda () (etaf-doc-ctx-follow-link ctx href))
                 :role 'link :bold t :help href)
              (etaf-node 'box (list :width body-w :wrap-mode 'word)
                         (list (etaf-node 'text (list :font-weight 'bold)
                                          (list title))))))))
    (etaf-node
     'column
     (list :width outer-w
           :cross-align 'start :item-gap '(lh 0)
           :background-color (etaf-doc-ctx-surface ctx 'raised)
           :border (etaf-doc-ctx-hairline ctx)
           :padding '((lh 1) (ch 2))
           :tab-index (cond ((not href) nil)
                            ((and link-title-p title) -1)
                            (t 0))
           :pointer (when href 'hand)
           :on-press (when href
                       (lambda () (etaf-doc-ctx-follow-link ctx href))))
     (delq nil
           (list pic-view
                 (when (or title desc) (etaf-node 'text nil '(" ")))
                 title-node
                 (when desc
                   (etaf-node 'box (list :width body-w :wrap-mode 'word)
                              (list (etaf-node 'text
                                               (list :color (etaf-doc-ctx-muted ctx))
                                               (list desc))))))))))

(defun etaf-doc-node-qrcode-view (ctx &optional opts)
  "Render centered `qrcode' View in CTX with OPTS.
OPTS accepts `:image-view', `:available-p', `:loading-text', `:missing-text'."
  (let ((title (etaf-doc-ctx-attr ctx :title))
        (img-view (plist-get opts :image-view))
        (avail-p (plist-get opts :available-p)))
    (etaf-node
     'column (list :width 'stretch :cross-align 'center :item-gap '(lh 0))
     (delq nil
           (list
            (when title
              (etaf-node 'text (list :color (etaf-doc-ctx-muted ctx)) (list title)))
            (or img-view
                (etaf-node 'text (list :color (etaf-doc-ctx-faint ctx))
                           (list (if avail-p
                                     (or (plist-get opts :loading-text) "（二维码生成中）")
                                   (or (plist-get opts :missing-text)
                                       "（需要 qrencode 才能画出二维码）"))))))))))

(provide 'etaf-doc-nodes-interactive)
;;; etaf-doc-nodes-interactive.el ends here
