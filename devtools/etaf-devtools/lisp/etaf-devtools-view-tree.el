;;; etaf-devtools-view-tree.el --- Virtualized Component & Host tree view -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Shared visual primitives (`etaf-devtools--chip', `etaf-devtools--action-btn')
;; and the virtualized Component/Host Tree panel (`etaf-devtools--tree-pane-view')
;; backed by `etaf-ui-virtual-list' so 1,000-3,000+ Host trees mount in
;; O(viewport) rows and auto-scroll on `j'/`k' selection movement.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-devtools-core)
(require 'etaf-devtools-overlay)
(require 'etaf-devtools-target)
(require 'etaf-devtools-model)

;;;; Reusable visual primitives (strict hover & typography discipline)

(defun etaf-devtools--chip (label active pal on-press &optional variant-color help)
  "Render a crisp single-row border-framed control chip without hover on active."
  (let* ((fg (if active
                 (or variant-color (plist-get pal :accent))
               (plist-get pal :muted)))
         (bg (if active
                 (cond
                  ((equal variant-color (plist-get pal :ok))
                   (plist-get pal :ok-soft))
                  ((equal variant-color (plist-get pal :warn))
                   (plist-get pal :warn-soft))
                  (t (plist-get pal :accent-soft)))
               (plist-get pal :surface)))
         (bdr (if active
                  (or variant-color (plist-get pal :accent))
                (plist-get pal :line-soft))))
    (etaf-view
     (box :padding '((lh 0) (ch 1))
          :background-color bg
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color bdr
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color bdr
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color bdr
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color bdr
          :flex-shrink 0
          :tab-index 0
          :aria-label label
          :aria-selected active
          :help-echo help
          :pointer (unless active 'hand)
          :hover-style (unless active
                         (list :background-color (plist-get pal :hover)))
          :on-press on-press
          (text :color fg :font-weight (if active 'bold 'normal)
                (expr label))))))

(defun etaf-devtools--action-btn (label pal on-press &optional help primary)
  "Render a crisp inline button with proper hover behavior."
  (let ((bg (if primary (plist-get pal :accent) (plist-get pal :surface2)))
        (fg (if primary (plist-get pal :accent-fg) (plist-get pal :ink)))
        (bdr (if primary (plist-get pal :accent) (plist-get pal :line))))
    (etaf-view
     (box :padding '((lh 0) (ch 1))
          :background-color bg
          :border-top-width '(px 1) :border-top-style 'solid :border-top-color bdr
          :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color bdr
          :border-left-width '(px 1) :border-left-style 'solid :border-left-color bdr
          :border-right-width '(px 1) :border-right-style 'solid :border-right-color bdr
          :flex-shrink 0
          :tab-index 0
          :aria-label label
          :help-echo help
          :pointer 'hand
          :hover-style (unless primary
                         (list :background-color (plist-get pal :hover)))
          :on-press on-press
          (text :color fg :font-weight (if primary 'bold 'normal)
                (expr label))))))

;;;; Tree flattening & filtering helpers (pure functions)

(defun etaf-devtools--host-matches-query-p (node q)
  "Return non-nil when Host NODE matches lowercased search token Q."
  (let ((tag (downcase (symbol-name (or (plist-get node :tag) 'host))))
        (did (downcase (or (plist-get node :dom-id) "")))
        (cls (downcase (mapconcat #'identity (or (plist-get node :classes) nil) " ")))
        (ref (downcase (if-let* ((r (plist-get node :ref))) (format "%s" r) "")))
        (txt (downcase (or (plist-get node :text-preview) ""))))
    (cond
     ((string-prefix-p "#" q)
      (string-match-p (regexp-quote (substring q 1)) did))
     ((string-prefix-p "." q)
      (string-match-p (regexp-quote (substring q 1)) cls))
     (t
      (let ((pat (regexp-quote q)))
        (or (string-match-p pat tag)
            (string-match-p pat did)
            (string-match-p pat cls)
            (string-match-p pat ref)
            (string-match-p pat txt)))))))

(defun etaf-devtools--node-matches-query-p (node query)
  "Return non-nil when tree NODE matches case-insensitive search QUERY."
  (if (string-empty-p query)
      t
    (let ((q (downcase query))
          (kind (plist-get node :kind)))
      (pcase kind
        ('component
         (let ((pat (regexp-quote q))
               (key (plist-get node :key))
               (ps (plist-get node :props-summary)))
           (or (string-match-p
                pat (downcase (symbol-name (or (plist-get node :name) 'comp))))
               (and key
                    (string-match-p
                     pat (downcase (etaf-devtools--safe-print key 40))))
               (and (stringp ps)
                    (string-match-p pat (downcase ps))))))
        ('host (etaf-devtools--host-matches-query-p node q))))))

(defun etaf-devtools--has-component-p (nodes)
  "Return non-nil when NODES contain any Component node.
Stops at the first Component found so Host spans are visited at most once."
  (cl-loop for node in nodes
           when (or (eq (plist-get node :kind) 'component)
                    (etaf-devtools--has-component-p
                     (plist-get node :children)))
           return t))

(defun etaf-devtools--flatten-search-walk (nodes depth mode query acc)
  "Single-pass O(N) search flatten of NODES at DEPTH onto reversed ACC.
Return `(ANY-MATCHED-P . NEW-ACC)'."
  (let ((any-matched nil))
    (dolist (node nodes)
      (let* ((kind (plist-get node :kind))
             (id (plist-get node :id))
             (kids (plist-get node :children))
             (show-self (or (eq mode 'full) (eq kind 'component))))
        (if (not show-self)
            (let ((sub (etaf-devtools--flatten-search-walk
                        kids depth mode query acc)))
              (when (car sub) (setq any-matched t))
              (setq acc (cdr sub)))
          (let* ((saved acc)
                 (self-match (etaf-devtools--node-matches-query-p node query))
                 (row (list :kind kind :id id :depth depth
                            :has-children nil :expanded t :node node))
                 (sub (etaf-devtools--flatten-search-walk
                       kids (1+ depth) mode query (cons row acc)))
                 (kid-match (car sub)))
            (if (or self-match kid-match)
                (progn
                  (when kid-match (plist-put row :has-children t))
                  (setq any-matched t
                        acc (cdr sub)))
              (setq acc saved))))))
    (cons any-matched acc)))

(defun etaf-devtools--flatten-browse-walk (nodes depth mode expanded acc)
  "Single-pass O(N) non-search flatten of NODES at DEPTH onto reversed ACC."
  (dolist (node nodes acc)
    (let* ((kind (plist-get node :kind))
           (id (plist-get node :id))
           (kids (plist-get node :children))
           (show-self (or (eq mode 'full) (eq kind 'component))))
      (if (not show-self)
          (setq acc (etaf-devtools--flatten-browse-walk
                     kids depth mode expanded acc))
        (let* ((uid (etaf-devtools--node-uid kind id))
               (has-kids (and (if (eq mode 'full)
                                  kids
                                (etaf-devtools--has-component-p kids))
                              t))
               (is-exp (and (hash-table-p expanded)
                            (gethash uid expanded))))
          (push (list :kind kind :id id :depth depth
                      :has-children has-kids :expanded is-exp :node node)
                acc)
          (when (and has-kids is-exp)
            (setq acc (etaf-devtools--flatten-browse-walk
                       kids (1+ depth) mode expanded acc))))))))

(defun etaf-devtools--flatten-tree (tree mode expanded query)
  "Flatten TREE into display rows in O(N) time for MODE (`full'/`components').
Each row is a plist `(:kind :id :depth :has-children :expanded :node)'."
  (let ((searching (not (string-empty-p (string-trim (or query ""))))))
    (nreverse
     (if searching
         (cdr (etaf-devtools--flatten-search-walk tree 0 mode query nil))
       (etaf-devtools--flatten-browse-walk tree 0 mode expanded nil)))))

(defun etaf-devtools--session-flat-rows (session)
  "Return cached flattened tree rows for SESSION, recomputing on input change."
  (let* ((tree (etaf-value (etaf-devtools-session-tree-ref session)))
         (mode (etaf-value (etaf-devtools-session-tree-mode-ref session)))
         (expanded (etaf-value (etaf-devtools-session-expanded-ref session)))
         (query (etaf-value (etaf-devtools-session-search-ref session)))
         (cached (etaf-devtools-session-flat-rows-cache session))
         (ckey (car cached)))
    (if (and cached
             (eq (nth 0 ckey) tree)
             (eq (nth 1 ckey) mode)
             (eq (nth 2 ckey) expanded)
             (equal (nth 3 ckey) query))
        (cdr cached)
      (let ((rows (etaf-devtools--flatten-tree tree mode expanded query)))
        (setf (etaf-devtools-session-flat-rows-cache session)
              (cons (list tree mode expanded query) rows))
        rows))))

(defun etaf-devtools--step-selection (session delta)
  "Move selected tree row in SESSION by DELTA (+1 or -1)."
  (let* ((rows (etaf-devtools--session-flat-rows session))
         (sk (etaf-value (etaf-devtools-session-selected-kind-ref session)))
         (sid (etaf-value (etaf-devtools-session-selected-id-ref session))))
    (when rows
      (let* ((cur (or (cl-position-if
                       (lambda (r)
                         (and (eq (plist-get r :kind) sk)
                              (eql (plist-get r :id) sid)))
                       rows)
                      0))
             (next-idx (max 0 (min (1- (length rows)) (+ cur delta))))
             (target (nth next-idx rows)))
        (etaf-devtools--session-select-node
         session (plist-get target :kind) (plist-get target :id))))))

;;;; Panel 1: Virtualized Tree view

(defun etaf-devtools--tree-row-meta (node is-comp id layout)
  "Build secondary metadata suffix string for tree NODE."
  (if is-comp
      (let ((key (plist-get node :key))
            (ps (plist-get node :props-summary)))
        (concat (format " #%d" id)
                (if key
                    (format " key:%s" (etaf-devtools--safe-print key 14))
                  "")
                (if (and ps (not (string-empty-p ps)) (not (eq layout 'narrow)))
                    (format " %s" ps)
                  "")))
    (let ((cls (plist-get node :classes))
          (did (plist-get node :dom-id))
          (ref (plist-get node :ref))
          (txt (plist-get node :text-preview)))
      (concat (if cls (concat "." (mapconcat #'identity cls ".")) "")
              (if did (format "#%s" did) "")
              (if (and ref (not did)
                       (not (and (consp ref) (eq (car ref) 'etaf-host))))
                  (format " :ref %s" ref) "")
              (if txt (format " %s" txt) "")))))

(defun etaf-devtools--tree-row-extra (node is-comp selected)
  "Build right-side render count, presentation, or geometry badge for NODE."
  (if is-comp
      (let ((rc (or (plist-get node :render-count) 1)))
        (when (> rc 1) (format " ×%d" rc)))
    (let ((pres (plist-get node :presentations))
          (geo (plist-get node :geometry)))
      (cond
       (pres (format " [pres: %s]" (mapconcat #'symbol-name pres ",")))
       ((and selected geo)
        (format " %d×%dL"
                (or (plist-get geo :width) 0)
                (or (plist-get geo :height) 0)))
       (t nil)))))

(defun etaf-devtools--tree-row-label
    (head head-col is-comp selected meta-fit extra pal)
  "Render homogeneous label box inside one tree row."
  (let ((extra-col (cond
                    ((and extra (not is-comp) (string-match-p "pres" extra))
                     (plist-get pal :warn))
                    (selected (plist-get pal :ok))
                    (t (plist-get pal :dim)))))
    (etaf-view
     (box :flex-basis '(ch 0) :flex-grow 1 :overflow 'hidden
          :pointer (unless selected 'hand)
          :hover-style (unless selected
                         (list :background-color (plist-get pal :hover)))
          (row :item-gap '(ch 0)
               (text :color head-col
                     :font-weight (if (or selected is-comp) 'bold 'normal)
                     (expr head))
               (expr (when (not (string-empty-p meta-fit))
                       (etaf-view
                        (text :color (if selected
                                         (plist-get pal :ink)
                                       (plist-get pal :muted))
                              (expr meta-fit)))))
               (expr (when extra
                       (etaf-view
                        (text :color extra-col (expr extra))))))))))

(defun etaf-devtools--tree-row-view
    (session row pal sel-kind sel-id layout pane-cols)
  "Render one single-line flattened tree ROW with 3px left rail on selection."
  (let* ((kind (plist-get row :kind))
         (id (plist-get row :id))
         (depth (plist-get row :depth))
         (has-kids (plist-get row :has-children))
         (expanded (plist-get row :expanded))
         (node (plist-get row :node))
         (selected (and (eq kind sel-kind) (eql id sel-id)))
         (indent (make-string (* depth 2) ?\s))
         (arrow (cond ((not has-kids) "  ") (expanded "▾ ") (t "▸ ")))
         (is-comp (eq kind 'component))
         (head (if is-comp
                   (format "<%s>" (plist-get node :name))
                 (symbol-name (or (plist-get node :tag) 'host))))
         (meta (etaf-devtools--tree-row-meta node is-comp id layout))
         (extra (etaf-devtools--tree-row-extra node is-comp selected))
         (used (+ 3 (* depth 2) 2 (string-width head)
                  (if extra (string-width extra) 0)))
         (meta-budget (max 0 (- pane-cols used 1)))
         (meta-fit (if (and (> meta-budget 2) (not (string-empty-p meta)))
                       (etaf-devtools--truncate meta meta-budget)
                     ""))
         (head-col (if is-comp (plist-get pal :accent)
                     (if selected (plist-get pal :ink) (plist-get pal :kw)))))
    (etaf-view
     (flex :key (format "%s:%s" kind id)
           :flex-direction 'row
           :width 'stretch
           :padding '((lh 0) (ch 1))
           :background-color (if selected
                                 (plist-get pal :select)
                               (plist-get pal :bg))
           :border-left-width '(px 3)
           :border-left-style 'solid
           :border-left-color (if selected
                                  (plist-get pal :accent)
                                (plist-get pal :bg))
           :tab-index 0
           :aria-selected selected
           :aria-label (format "%s%s" head meta)
           :on-press (lambda ()
                       (etaf-devtools--session-select-node
                        session kind id nil (eq layout 'narrow)))
           (text :color (plist-get pal :dim) (expr indent))
           (box :flex-shrink 0 :tab-index -1
                :pointer (when has-kids 'hand)
                :on-press (when has-kids
                            (lambda ()
                              (etaf-devtools--session-toggle-expand
                               session kind id)))
                (text :color (plist-get pal :dim) (expr arrow)))
           (expr (etaf-devtools--tree-row-label
                  head head-col is-comp selected meta-fit extra pal))))))

(defun etaf-devtools--tree-mode-seg (session target-mode label active pal)
  "Render one segmented mode toggle button in the Tree toolbar."
  (etaf-view
   (box :padding '((lh 0) (ch 1))
        :background-color (if active
                              (plist-get pal :select)
                            (plist-get pal :surface))
        :tab-index 0
        :aria-selected active
        :pointer (unless active 'hand)
        :hover-style (unless active
                       (list :background-color (plist-get pal :hover)))
        :on-press (lambda ()
                    (etaf-set-value
                     (etaf-devtools-session-tree-mode-ref session)
                     target-mode))
        (text :color (if active (plist-get pal :ink) (plist-get pal :muted))
              :font-weight (if active 'bold 'normal)
              (expr label)))))

(defun etaf-devtools--tree-toolbar-view (session mode layout pal)
  "Render mode toggle and search filter bar above the virtualized Tree list."
  (let ((comp-active (eq mode 'components))
        (full-active (eq mode 'full))
        (bdr (plist-get pal :line)))
    (etaf-view
     (flex :flex-direction 'row
           :width 'stretch
           :padding '((lh 0) (ch 1))
           :column-gap '(ch 1)
           :align-items 'center
           (row :border-top-width '(px 1) :border-top-style 'solid :border-top-color bdr
                :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color bdr
                :border-left-width '(px 1) :border-left-style 'solid :border-left-color bdr
                :border-right-width '(px 1) :border-right-style 'solid :border-right-color bdr
                :flex-shrink 0
                (expr (etaf-devtools--tree-mode-seg
                       session 'components "组件" comp-active pal))
                (expr (etaf-devtools--tree-mode-seg
                       session 'full "完整树" full-active pal)))
           (box :flex-basis '(ch 0) :flex-grow 1
                :padding '((lh 0) (ch 1))
                :background-color (plist-get pal :surface)
                :border-top-width '(px 1) :border-top-style 'solid :border-top-color bdr
                :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color bdr
                :border-left-width '(px 1) :border-left-style 'solid :border-left-color bdr
                :border-right-width '(px 1) :border-right-style 'solid :border-right-color bdr
                (etaf-text-input
                 :ref 'dt-tree-search
                 :bind (etaf-devtools-session-search-ref session)
                 :variant 'plain
                 :hide-label t
                 :rows 1
                 :placeholder (if (eq layout 'narrow)
                                  "/ 过滤节点..."
                                "/ 搜组件、#id、.class 或文本...")))))))

(defun etaf-devtools--tree-pane-view (session pal layout height-rows pane-cols)
  "Render Tree toolbar + `etaf-ui-virtual-list' node tree (O(viewport) rows)."
  (let* ((mode (etaf-value (etaf-devtools-session-tree-mode-ref session)))
         (tree (etaf-value (etaf-devtools-session-tree-ref session)))
         (sel-kind (etaf-value (etaf-devtools-session-selected-kind-ref session)))
         (sel-id (etaf-value (etaf-devtools-session-selected-id-ref session)))
         (rows (etaf-devtools--session-flat-rows session))
         (sel-key (when (and sel-kind sel-id)
                    (format "%s:%s" sel-kind sel-id)))
         (empty-msg (if tree
                        "没有匹配当前过滤条件的节点"
                      "当前没有已挂载的 ETAF 应用；打开任意 ETAF 应用后将自动连接")))
    (etaf-view
     (column :width 'stretch :item-gap '(lh 0)
             (expr (etaf-devtools--tree-toolbar-view session mode layout pal))
             (etaf-ui-virtual-list
              :ref 'dt-tree-vlist
              :label "DevTools Tree"
              :items rows
              :item-key (lambda (r)
                          (format "%s:%s"
                                  (plist-get r :kind) (plist-get r :id)))
              :item-height 1
              :overscan 4
              :width 'stretch
              :height (list 'lh (max 4 height-rows))
              :focus-group 'vertical
              :selected-key sel-key
              :empty-view (etaf-view
                           (box :padding '((lh 1) (ch 2))
                                (text :color (plist-get pal :muted)
                                      (expr empty-msg))))
              :render-item (lambda (r _idx _sel-p)
                             (etaf-devtools--tree-row-view
                              session r pal sel-kind sel-id
                              layout pane-cols)))))))

(provide 'etaf-devtools-view-tree)
;;; etaf-devtools-view-tree.el ends here
