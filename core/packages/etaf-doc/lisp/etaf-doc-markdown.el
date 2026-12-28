;;; etaf-doc-markdown.el --- Markdown document rendering for etaf-doc -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Block-level Markdown document rendering shared by ETAF applications.
;; Delegates inline run flattening and media helpers to
;; `etaf-doc-markdown-inline-view', fenced code blocks to
;; `etaf-doc-markdown-code', and pipe tables/HTML blocks to
;; `etaf-doc-markdown-table'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-theme)
(require 'etaf-doc-markdown-parse)
(require 'etaf-doc-highlight)
(require 'etaf-doc-span)
(require 'etaf-doc-markdown-inline-view)
(require 'etaf-doc-markdown-code)
(require 'etaf-doc-markdown-table)

;;; ---------------------------------------------------------------------------
;;; Inline popup cards & paragraph segmentation
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--inline-popup-card (title blocks state-key env)
  "Return a compact inline explanation card for TITLE and BLOCKS in ENV."
  (let* ((accent (etaf-doc-markdown--env-color env :accent))
         (panel (etaf-doc-markdown--env-color-or env :panel :panel2))
         (border (etaf-doc-markdown--env-color env :border))
         (muted (etaf-doc-markdown--env-color env :muted))
         (hover (etaf-doc-markdown--hover-fill env)))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0)
           :background-color panel
           :border-top (list '(px 1) 'solid border)
           :border-right (list '(px 1) 'solid border)
           :border-bottom (list '(px 1) 'solid border)
           :border-left (list '(px 3) 'solid accent)
           :padding '((lh 0) (ch 2)))
     (append
      (list
       (etaf-node
        'flex
        (list :width 'stretch :align-items 'center)
        (list
         (etaf-node 'text (list :color accent :font-weight 'bold) (list title))
         (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
         (etaf-node 'text
                    (append
                     (list :color muted :role 'button :tab-index 0
                           :pointer 'hand :help-echo "收起说明"
                           :on-press (lambda ()
                                       (etaf-doc-markdown--set-block-state
                                        env state-key nil)))
                     (when hover
                       (list :hover-style (list :background-color hover))))
                    (list " × ")))))
      (etaf-doc-markdown-view-blocks blocks env t)))))

(defun etaf-doc-markdown--collect-inline-popups (nodes env)
  "Return open inline annotation/abbreviation detail Views for NODES in ENV."
  (let ((popups nil)
        (seen (make-hash-table :test #'equal))
        (annotations (plist-get env :annotations)))
    (cl-labels
        ((walk (items)
           (dolist (node items)
             (pcase (plist-get node :type)
               ('annotation-ref
                (let* ((label (plist-get node :label))
                       (key (cons 'annotation label)))
                  (when (and (not (gethash key seen))
                             (etaf-doc-markdown--block-state env key nil))
                    (puthash key t seen)
                    (when-let* ((blocks (cdr (assoc label annotations))))
                      (push (etaf-doc-markdown--inline-popup-card
                             label blocks key env)
                            popups)))))
               ('abbreviation
                (let* ((word (plist-get node :text))
                       (title (plist-get node :title))
                       (key (cons 'abbr word)))
                  (when (and (not (gethash key seen))
                             (etaf-doc-markdown--block-state env key nil))
                    (puthash key t seen)
                    (push (etaf-doc-markdown--inline-popup-card
                           word
                           (list (list :type 'paragraph
                                       :children (list (list :type 'text
                                                             :text title))))
                           key env)
                          popups))))
               (_ (when-let* ((kids (plist-get node :children)))
                    (walk kids)))))))
      (walk nodes))
    (nreverse popups)))

(defun etaf-doc-markdown--inline-blank-p (node)
  "Return non-nil when inline NODE is a comment or whitespace-only text."
  (let ((type (plist-get node :type)))
    (or (eq type 'comment)
        (and (eq type 'text)
             (string-blank-p (or (plist-get node :text) ""))))))

(defun etaf-doc-markdown--flow-media-inline (node)
  "Return (KIND . PAYLOAD) if inline NODE can stand as a flow media figure."
  (pcase (plist-get node :type)
    ('image (cons 'image node))
    ('html
     (when-let* ((media (etaf-doc-markdown--inline-html-image node)))
       (cons (or (plist-get media :kind) 'image) media)))
    ('link
     (let ((items (cl-remove-if #'etaf-doc-markdown--inline-blank-p
                                (plist-get node :children))))
       (when (= 1 (length items))
         (when-let* ((inner (etaf-doc-markdown--flow-media-inline (car items))))
           (let ((href (plist-get node :url)))
             (cons (car inner)
                   (if href
                       (plist-put (copy-sequence (cdr inner)) :link href)
                     (cdr inner))))))))))

(defun etaf-doc-markdown--paragraph-segments (children)
  "Partition paragraph CHILDREN into ordered text and media flow segments."
  (let ((lines nil)
        (cur nil)
        (breaks nil))
    (dolist (child children)
      (if (eq (plist-get child :type) 'break)
          (progn
            (push (nreverse cur) lines)
            (push child breaks)
            (setq cur nil))
        (push child cur)))
    (push (nreverse cur) lines)
    (setq lines (nreverse lines)
          breaks (nreverse breaks))
    (let ((segments nil)
          (prose-acc nil)
          (pending-break nil)
          (i 0)
          (n (length lines)))
      (while (< i n)
        (let* ((line (nth i lines))
               (brk (and (< i (1- n)) (nth i breaks)))
               (non-blank (cl-remove-if #'etaf-doc-markdown--inline-blank-p line))
               (media (and (= 1 (length non-blank))
                           (etaf-doc-markdown--flow-media-inline (car non-blank)))))
          (cond
           (media
            (when prose-acc
              (push (list :text (nreverse prose-acc)) segments)
              (setq prose-acc nil))
            (setq pending-break nil)
            (push (list :media (car media) (cdr media)) segments))
           (non-blank
            (when (and prose-acc pending-break)
              (push pending-break prose-acc))
            (dolist (node line) (push node prose-acc))
            (setq pending-break brk))
           (t
            (when (and prose-acc brk)
              (setq pending-break brk)))))
        (setq i (1+ i)))
      (when prose-acc
        (push (list :text (nreverse prose-acc)) segments))
      (nreverse segments))))

(defun etaf-doc-markdown--paragraph-node (block env)
  "Return the paragraph View of BLOCK in ENV."
  (let* ((children (plist-get block :children))
         (in-table (plist-get env :table-cell)))
    (cond
     ((cl-every (lambda (child) (eq (plist-get child :type) 'comment)) children)
      nil)
     (in-table
      (if (and (= 1 (length children))
               (eq (plist-get (car children) :type) 'image))
          (etaf-doc-markdown--render-media 'table-image (car children) env)
        (etaf-node 'box
                   (list :width 'stretch :wrap-mode 'word)
                   (etaf-doc-markdown--runs-view children env nil))))
     (t
      (let* ((segments (etaf-doc-markdown--paragraph-segments children))
             (views
              (if segments
                  (delq nil
                        (mapcar
                         (lambda (seg)
                           (pcase (car seg)
                             (:media
                              (etaf-doc-markdown--render-media
                               (nth 1 seg) (nth 2 seg) env))
                             (:text
                              (etaf-node 'box
                                         (list :width 'stretch :wrap-mode 'word)
                                         (etaf-doc-markdown--runs-view
                                          (nth 1 seg) env nil)))))
                         segments))
                (list (etaf-node 'box
                                 (list :width 'stretch :wrap-mode 'word)
                                 (etaf-doc-markdown--runs-view children env nil)))))
             (popups (etaf-doc-markdown--collect-inline-popups children env))
             (all (append views popups)))
        (cond
         ((null all) nil)
         ((= 1 (length all)) (car all))
         (t (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) all))))))))

;;; ---------------------------------------------------------------------------
;;; Headings, blockquotes & alerts
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--heading-node (block env)
  "Return the heading View of BLOCK in ENV."
  (let* ((level (plist-get block :level))
         (grid (plist-get env :line-grid))
         (heading-underline (etaf-doc-markdown--heading-underline-p env))
         (color (cond ((>= level 5) (etaf-doc-markdown--env-color env :muted))
                      ((and grid (= level 1))
                       (etaf-doc-markdown--env-color env :accent))
                      (t (etaf-doc-markdown--env-color env :heading))))
         (base (append (list :bold t)
                       (unless heading-underline (list :no-underline t))))
         (children
          (etaf-doc-markdown--runs-view
           (plist-get block :children) env base
           (append (unless grid
                     (list :font-size (etaf-doc-markdown--heading-ratio level)))
                   (list :color color)))))
    (etaf-node 'box
               (append
                (list :id (plist-get block :id)
                      :width 'stretch
                      :margin '((lh 0) (ch 0)))
                (when (and grid (= level 2))
                  (list :border-left
                        (list '(px 3) 'solid
                              (etaf-doc-markdown--env-color env :accent))
                        :padding-left '(ch 1)))
                (when (and (not grid) heading-underline (<= level 2))
                  (list :border-bottom
                        (list '(px 1) 'solid
                              (etaf-doc-markdown--env-color-or
                               env :heading-rule :border))
                        :padding-bottom '(lh 0.35))))
               children)))

(defconst etaf-doc-markdown--blockquote-pad-h 2
  "Horizontal inner padding in character cells for blockquotes and alerts.")

(defconst etaf-doc-markdown--blockquote-bar-cols 1
  "Horizontal character cell consumed by a blockquote left accent bar.")

(defconst etaf-doc-markdown--alert-defaults
  '((note "Note" :accent :accent-soft "i")
    (info "Info" :accent :accent-soft "i")
    (tip "Tip" :ok :ok-soft "✔")
    (important "Important" :important :important-soft "★")
    (warning "Warning" :warn :warn-soft "⚠")
    (caution "Caution" :danger :danger-soft "⊘")
    (danger "Danger" :danger :danger-soft "⊘"))
  "GitHub and Obsidian alert kinds with default label, color keys and icon.")

(defun etaf-doc-markdown--alert-spec (kind env)
  "Return (LABEL COLOR-KEY SOFT-KEY ICON) for alert KIND in ENV, or nil."
  (let* ((name (intern-soft (downcase kind)))
         (spec (and name (cdr (assq name etaf-doc-markdown--alert-defaults)))))
    (when spec
      (if-let* ((label (cdr (assq name (plist-get env :alert-labels)))))
          (cons label (cdr spec))
        spec))))

(defun etaf-doc-markdown--alert-kind (blocks env)
  "Return (KIND COLLAPSIBLE DEFAULT-OPEN CUSTOM-TITLE) for alert BLOCKS, or nil."
  (let* ((first (car blocks))
         (children (and first (eq (plist-get first :type) 'paragraph)
                        (plist-get first :children)))
         (text (and children (eq (plist-get (car children) :type) 'text)
                    (plist-get (car children) :text))))
    (when (and text
               (string-match
                "\\`\\[!\\([A-Za-z]+\\)\\]\\([+-]\\)?\\(?:[ \t]+\\([^\n]+\\)\\)?\\(?:\n\\|\\'\\)"
                text))
      (let* ((kind (downcase (match-string 1 text)))
             (fold (match-string 2 text))
             (custom (match-string 3 text))
             (custom (and custom (not (string-blank-p custom)) (string-trim custom))))
        (when (etaf-doc-markdown--alert-spec kind env)
          (list kind (and fold t) (not (equal fold "-")) custom))))))

(defun etaf-doc-markdown--alert-blocks (blocks)
  "Return BLOCKS with the leading alert marker line removed."
  (let* ((first (car blocks))
         (children (plist-get first :children))
         (first-child (car children))
         (text (plist-get first-child :text))
         (rest (string-trim-left
                (replace-regexp-in-string
                 "\\`\\[![A-Za-z]+\\][+-]?[^\n]*\n?" "" text)))
         (trimmed-len (- (length text) (length rest)))
         (rest-children
          (if (string-empty-p rest)
              (cdr children)
            (let ((copy (plist-put (copy-sequence first-child) :text rest))
                  (sp (plist-get first-child :source-span)))
              (when (and (consp sp) (<= (+ (car sp) trimmed-len) (cdr sp)))
                (setq copy (plist-put copy :source-span
                                      (cons (+ (car sp) trimmed-len) (cdr sp)))))
              (cons copy (cdr children))))))
    (while (eq (plist-get (car rest-children) :type) 'break)
      (setq rest-children (cdr rest-children)))
    (if rest-children
        (cons (plist-put (copy-sequence first) :children rest-children)
              (cdr blocks))
      (cdr blocks))))

(defun etaf-doc-markdown--alert-node (block alert-info env)
  "Return callout alert View for BLOCK described by ALERT-INFO in ENV."
  (let* ((children (plist-get block :children))
         (kind (nth 0 alert-info))
         (collapsible (nth 1 alert-info))
         (default-open (nth 2 alert-info))
         (custom-title (nth 3 alert-info))
         (spec (etaf-doc-markdown--alert-spec kind env))
         (color (etaf-doc-markdown--env-color env (nth 1 spec)))
         (soft (etaf-doc-markdown--env-color env (nth 2 spec)))
         (open (if collapsible
                   (etaf-doc-markdown--block-state
                    env (cons 'alert-open (plist-get block :begin))
                    default-open)
                 t))
         (label (or custom-title (nth 0 spec)))
         (hover (and collapsible (etaf-doc-markdown--hover-fill env 'soft)))
         (pad-ch (list 'ch etaf-doc-markdown--blockquote-pad-h))
         (inset (+ (* 2 etaf-doc-markdown--blockquote-pad-h)
                   etaf-doc-markdown--blockquote-bar-cols))
         (header
          (if collapsible
              (etaf-node
               'text
               (append
                (list :color color :font-weight 'bold
                      :role 'button :tab-index 0 :pointer 'hand
                      :aria-expanded (if open t 'false)
                      :help-echo (if open "收起提示块" "展开提示块")
                      :on-press
                      (lambda ()
                        (etaf-doc-markdown--set-block-state
                         env (cons 'alert-open (plist-get block :begin))
                         (not open))))
                (when hover (list :hover-style (list :background-color hover))))
               (list (format "%s %s %s" (if open "▾" "▸") (nth 3 spec) label)))
            (etaf-node 'text
                       (list :color color :font-weight 'bold)
                       (list (format "%s %s" (nth 3 spec) label))))))
    (etaf-node 'box
               (list :width 'stretch
                     :background-color soft
                     :border-left (list '(px 3) 'solid color)
                     :padding-top '(lh 0)
                     :padding-bottom '(lh 0)
                     :padding-left pad-ch
                     :padding-right pad-ch)
               (append
                (list header)
                (when open
                  (etaf-doc-markdown-view-blocks
                   (etaf-doc-markdown--alert-blocks children)
                   (etaf-doc-markdown--narrow-env env inset) t))))))

(defun etaf-doc-markdown--blockquote-node (block env)
  "Return the blockquote View of BLOCK in ENV."
  (let* ((children (plist-get block :children))
         (alert-info (and (plist-get (plist-get env :features) :alerts)
                          (etaf-doc-markdown--alert-kind children env))))
    (if alert-info
        (etaf-doc-markdown--alert-node block alert-info env)
      (let ((pad-ch (list 'ch etaf-doc-markdown--blockquote-pad-h))
            (inset (+ (* 2 etaf-doc-markdown--blockquote-pad-h)
                      etaf-doc-markdown--blockquote-bar-cols)))
        (etaf-node 'box
                   (list :width 'stretch
                         :background-color (etaf-doc-markdown--env-color env :quote-bg)
                         :border-left (list '(px 3) 'solid
                                            (etaf-doc-markdown--env-color env :quote-bar))
                         :color (etaf-doc-markdown--env-color env :muted)
                         :padding-top '(lh 0)
                         :padding-bottom '(lh 0)
                         :padding-left pad-ch
                         :padding-right pad-ch)
                   (etaf-doc-markdown-view-blocks
                    children (etaf-doc-markdown--narrow-env env inset)))))))

;;; ---------------------------------------------------------------------------
;;; Lists, footnotes, definition lists & math
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--thematic-break-node (&optional env)
  "Return the thematic break View in ENV."
  (etaf-doc-markdown--divider nil env))

(defun etaf-doc-markdown--list-item-marker (block item index ordered start marks env)
  "Return marker View for list ITEM at 1-based INDEX in BLOCK."
  (let ((checked (plist-get item :checked)))
    (cond
     ((plist-get item :task)
      (let* ((on-toggle (plist-get env :on-toggle-task))
             (item-index index)
             (hover (and (functionp on-toggle)
                         (etaf-doc-markdown--hover-fill env))))
        (etaf-node
         'text
         (append
          (list :color (if checked
                           (etaf-doc-markdown--env-color env :accent)
                         (etaf-doc-markdown--env-color env :muted)))
          (when (functionp on-toggle)
            (list :role 'checkbox :tab-index 0 :pointer 'hand
                  :aria-checked (if checked t 'false)
                  :help-echo (if checked "标记为未完成" "标记为已完成")
                  :on-press (lambda ()
                              (funcall on-toggle block item item-index))))
          (when hover (list :hover-style (list :background-color hover))))
         (list (if checked "■" "□")))))
     (ordered
      (etaf-node 'text
                 (list :color (etaf-doc-markdown--env-color env :muted))
                 (list (format (format "%%%ds" marks)
                               (format "%d." (+ start (1- index)))))))
     (t
      (etaf-node 'text
                 (list :color (etaf-doc-markdown--env-color env :muted))
                 (list "•"))))))

(defun etaf-doc-markdown--list-node (block env)
  "Return the list View of BLOCK in ENV."
  (let* ((tight (plist-get block :tight))
         (ordered (plist-get block :ordered))
         (start (or (plist-get block :start) 1))
         (marks (cl-loop for item in (plist-get block :items)
                         for number from start
                         maximize (cond ((plist-get item :task) 1)
                                        (ordered (length (format "%d." number)))
                                        (t 1))))
         (marker-cols (1+ marks))
         (index 0)
         (items nil))
    (dolist (item (plist-get block :items))
      (cl-incf index)
      (let ((marker (etaf-doc-markdown--list-item-marker
                     block item index ordered start marks env))
            (content (etaf-doc-markdown-view-blocks
                      (plist-get item :children)
                      (etaf-doc-markdown--narrow-env env (1+ marker-cols))
                      tight)))
        (push (etaf-node 'flex
                         (list :width 'stretch)
                         (list
                          (etaf-node 'box
                                     (list :width (list 'ch marker-cols) :flex-shrink 0)
                                     (list marker))
                          (etaf-node 'column
                                     (list :width 'stretch :min-width '(ch 0))
                                     content)))
              items)))
    (etaf-node 'column
               (list :width 'stretch :item-gap (list 'lh (if tight 0 1)))
               (nreverse items))))

(defun etaf-doc-markdown--footnote-def-node (block env)
  "Return the footnote definition View of BLOCK in ENV."
  (let* ((label (plist-get block :label))
         (ref-fn (plist-get env :footnote-ref))
         (ref (and (functionp ref-fn) (funcall ref-fn label)))
         (back-fn (plist-get env :footnote-back))
         (accent (etaf-doc-markdown--env-color env :accent)))
    (etaf-node 'box
               (append (list :width 'stretch :wrap-mode 'word
                             :id (format "footnote-%s" label))
                       (when ref (list :ref ref)))
               (append
                (list (etaf-node 'text
                                 (list :color accent :font-weight 'bold)
                                 (list (format "[%s] " (plist-get block :number)))))
                (etaf-doc-markdown--runs-view
                 (cl-loop for child in (plist-get block :children)
                          append (if (eq (plist-get child :type) 'paragraph)
                                     (plist-get child :children)
                                   nil))
                 env nil)
                (when (functionp back-fn)
                  (let ((hover (etaf-doc-markdown--hover-fill env)))
                    (list (etaf-node 'text nil (list " "))
                          (etaf-node 'text
                                     (append
                                      (list :color accent :role 'link :tab-index 0
                                            :pointer 'hand
                                            :help-echo (format "返回脚注 %s 引用处" label)
                                            :on-press (lambda () (funcall back-fn label)))
                                      (when hover
                                        (list :hover-style (list :background-color hover))))
                                     (list "↩")))))))))

(defun etaf-doc-markdown--definition-list-node (block env)
  "Return the definition list View of BLOCK in ENV."
  (let ((rule (etaf-doc-markdown--env-color env :border))
        (items nil))
    (dolist (item (plist-get block :items))
      (let ((rows nil))
        (push (etaf-node 'box
                         (list :width 'stretch :wrap-mode 'word)
                         (etaf-doc-markdown--runs-view (plist-get item :children)
                                                      env (list :bold t)))
              rows)
        (dolist (definition (plist-get item :definitions))
          (let* ((children (plist-get definition :children))
                 (first (car children))
                 (rest (cdr children)))
            (push (etaf-node 'box
                             (list :width 'stretch :wrap-mode 'word
                                   :border-left (list '(px 2) 'solid rule)
                                   :padding-left '(ch 2))
                             (append
                              (when (and first
                                         (eq (plist-get first :type) 'paragraph))
                                (etaf-doc-markdown--runs-view
                                 (plist-get first :children) env nil))
                              (mapcan (lambda (child)
                                        (etaf-doc-markdown--view-block child env))
                                      rest)))
                  rows)))
        (push (etaf-node 'column
                         (list :width 'stretch :item-gap '(lh 0))
                         (nreverse rows))
              items)))
    (etaf-node 'column
               (list :width 'stretch :item-gap '(lh 1))
               (nreverse items))))

(defun etaf-doc-markdown--math-node (block env)
  "Return the display formula View of BLOCK in ENV."
  (let ((span (when (and (integerp (plist-get block :begin))
                         (integerp (plist-get block :end)))
                (cons (plist-get block :begin) (plist-get block :end)))))
    (or (when-let* ((renderer (plist-get env :render-math)))
          (funcall renderer block env))
        (etaf-node 'box
                   (list :width 'stretch :text-align 'center
                         :padding '((lh 1) (ch 0)))
                   (list (etaf-node 'text
                                    (list :font-style 'italic
                                          :color (etaf-doc-markdown--env-color env :ink))
                                    (list (etaf-doc-span-propertize
                                           (etaf-doc-markdown-math-text
                                            (or (plist-get block :text) ""))
                                           span))))))))

;;; ---------------------------------------------------------------------------
;;; Top-level block dispatch
;;; ---------------------------------------------------------------------------

(defun etaf-doc-markdown--view-block (block env)
  "Return the list of Views for one BLOCK in ENV."
  (pcase (plist-get block :type)
    ('heading (list (etaf-doc-markdown--heading-node block env)))
    ('paragraph
     (when-let* ((node (etaf-doc-markdown--paragraph-node block env)))
       (list node)))
    ('code-block (list (etaf-doc-markdown--code-block-node block env)))
    ('blockquote (list (etaf-doc-markdown--blockquote-node block env)))
    ('list (list (etaf-doc-markdown--list-node block env)))
    ('table (list (etaf-doc-markdown--table-node block env)))
    ('thematic-break (list (etaf-doc-markdown--thematic-break-node env)))
    ('html-block
     (when-let* ((node (etaf-doc-markdown--html-block-node block env)))
       (list node)))
    ('footnote-def (list (etaf-doc-markdown--footnote-def-node block env)))
    ('definition-list (list (etaf-doc-markdown--definition-list-node block env)))
    ('math (list (etaf-doc-markdown--math-node block env)))
    ('comment nil)
    (_ nil)))

(defun etaf-doc-markdown-view-block (block env)
  "Return BLOCK rendered as one ETAF View, or nil when nothing renders."
  (let ((views (etaf-doc-markdown--view-block block env)))
    (cond
     ((null views) nil)
     ((null (cdr views)) (car views))
     (t (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) views)))))

(defun etaf-doc-markdown-view-blocks (blocks env &optional tight)
  "Return the list of Views for BLOCKS in ENV, in document order."
  (let ((nodes nil)
        (first t))
    (dolist (block blocks)
      (when-let* ((views (etaf-doc-markdown--view-block block env)))
        (unless (or first tight)
          (push (etaf-doc-markdown--spacer) nodes))
        (setq first nil)
        (dolist (view views)
          (when view (push view nodes)))))
    (nreverse nodes)))

(defun etaf-doc-markdown--normalize-render-env (env features)
  "Normalize ENV (render env plist or direct palette) and attach FEATURES."
  (let ((norm (cond
               ((and (consp env) (consp (car env)))
                (list :palette env))
               ((and (consp env) (keywordp (car env))
                     (not (plist-member env :palette))
                     (or (etaf-doc-theme--dual-p env)
                         (plist-member env :ink)))
                (list :palette env))
               (t (copy-sequence env)))))
    (if (and features (not (plist-member norm :features)))
        (plist-put norm :features features)
      norm)))

(defun etaf-doc-markdown-render (source env &optional flavor tight)
  "Parse and render Markdown SOURCE in ENV as one ETAF View, or nil.
SOURCE may be a Markdown string, a parsed document plist from
`etaf-doc-markdown-parse', or a list of block plists.  ENV is a rendering
environment plist (`:palette' accepts both `etaf-dual-theme-palette' plists
and legacy alists) or a palette directly.  Optional FLAVOR selects the
Markdown dialect when SOURCE is a string; TIGHT suppresses blank spacer lines."
  (let* ((doc (cond
               ((stringp source) (etaf-doc-markdown-parse source flavor))
               ((and (consp source) (keywordp (car source))
                     (plist-member source :children))
                source)
               (t nil)))
         (blocks (if doc (plist-get doc :children) source))
         (features (and doc (plist-get doc :features)))
         (render-env (etaf-doc-markdown--normalize-render-env env features))
         (views (etaf-doc-markdown-view-blocks blocks render-env tight)))
    (cond
     ((null views) nil)
     ((null (cdr views)) (car views))
     (t (etaf-node 'column (list :width 'stretch :item-gap '(lh 0)) views)))))

(provide 'etaf-doc-markdown)
;;; etaf-doc-markdown.el ends here
