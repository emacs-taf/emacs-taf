;;; etaf-doc-widgets-live.el --- Shared comparison & living-doc widgets -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared comparison and Emacs living-document widget views used by both
;; `etaf-md' and `etaf-org': `diff', `pros-cons', `demo', `include',
;; `code-ref', `symbol', `project-tree', `git-log', `git-diff' and `run'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc-ctx)
(require 'etaf-doc-widgets)

;;; ---------------------------------------------------------------------------
;;; Shared asset notice & source-card helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-widgets--asset-notice (ctx data loading-msg)
  "Return loading or error notice View for asset DATA, or nil when ready."
  (cond
   ((or (null data) (plist-get data :loading))
    (etaf-doc-widget-notice (etaf-doc-ctx-palette ctx) loading-msg 'loading))
   ((plist-get data :error)
    (etaf-doc-widget-notice (etaf-doc-ctx-palette ctx) (plist-get data :error) 'danger))
   (t nil)))

(defun etaf-doc-widgets--source-card (ctx title meta code-text lang start-line abs-path)
  "Render a single-frame living-doc source card in CTX."
  (let ((code-fn (etaf-doc-ctx-code-view-fn ctx))
        (open-fn (etaf-doc-ctx-open-file-fn ctx)))
    (etaf-node
     'box (list :width 'stretch :translate 'no)
     (list
      (etaf-doc-widget-source-card
       (etaf-doc-ctx-palette ctx) title meta
       (when (functionp code-fn) (funcall code-fn ctx code-text lang start-line))
       (list :border (etaf-doc-ctx-hairline ctx)
             :background (etaf-doc-ctx-surface ctx 'raised)
             :actions
             (delq nil
                   (list
                    (when (and abs-path (functionp open-fn))
                      (etaf-doc-ctx-leaf-button
                       ctx "跳源码"
                       (lambda () (funcall open-fn abs-path start-line))
                       :role 'link :help (format "在 Emacs 中打开 %s" abs-path)))
                    (etaf-doc-ctx-leaf-button
                     ctx "复制"
                     (lambda ()
                       (kill-new (or code-text ""))
                       (message "已复制源码片段"))
                     :help "复制此源码片段")))))))))

;;; ---------------------------------------------------------------------------
;;; 1. Diff (paired split & unified LCS)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-widgets--diff-cell-bg (ctx op)
  "Return background fill for diff OP cell in CTX."
  (cond
   ((null op) (etaf-doc-ctx-surface ctx 'sunken))
   ((eq (car op) 'add) (or (etaf-doc-ctx-color ctx :ok-soft)
                           (etaf-doc-ctx-surface ctx 'raised)))
   ((eq (car op) 'del) (or (etaf-doc-ctx-color ctx :danger-soft)
                           (etaf-doc-ctx-surface ctx 'raised)))
   (t nil)))

(defun etaf-doc-widgets--diff-cell-view (ctx op side old-runs new-runs omit-bg)
  "Return one static diff cell View for OP on SIDE (`left', `right', `unified')."
  (let* ((mono (etaf-doc-ctx-mono ctx))
         (ink (etaf-doc-ctx-ink ctx))
         (faint (etaf-doc-ctx-faint ctx))
         (ok-fg (etaf-doc-ctx-accent ctx 'success))
         (del-fg (etaf-doc-ctx-accent ctx 'danger))
         (bg (unless omit-bg (etaf-doc-widgets--diff-cell-bg ctx op))))
    (if (null op)
        (etaf-node 'box (append (list :width 'stretch :padding '((lh 0) (ch 1)))
                                (when bg (list :background-color bg)))
                   (list (etaf-node 'text (list :font-family mono :color faint) '(" "))))
      (let* ((kind (nth 0 op))
             (old-no (nth 1 op))
             (new-no (nth 2 op))
             (num (if (eq side 'right) new-no (or old-no new-no)))
             (txt (nth 3 op))
             (sig (pcase kind ('add "+") ('del "-") (_ " ")))
             (sig-col (pcase kind ('add ok-fg) ('del del-fg) (_ faint)))
             (num-str (if num (format "%3d " num) "    "))
             (line-runs
              (cond
               ((and (eq side 'right) new-no new-runs (<= new-no (length new-runs)))
                (aref new-runs (1- new-no)))
               ((and (eq kind 'add) new-no new-runs (<= new-no (length new-runs)))
                (aref new-runs (1- new-no)))
               ((and old-no old-runs (<= old-no (length old-runs)))
                (aref old-runs (1- old-no)))
               (t nil)))
             (code-nodes
              (if (and line-runs (not (string-empty-p txt)))
                  (mapcar (lambda (seg)
                            (let ((p (copy-sequence (plist-get seg :props))))
                              (when mono (setq p (plist-put p :font-family mono)))
                              (unless (plist-get p :color) (setq p (plist-put p :color ink)))
                              (etaf-node 'text p (list (or (plist-get seg :text) "")))))
                          line-runs)
                (list (etaf-node 'text (list :font-family mono :color ink)
                                 (list (if (string-empty-p txt) " " txt)))))))
        (etaf-node
         'flex (append (list :width 'stretch :padding '((lh 0) (ch 1)))
                       (when bg (list :background-color bg)))
         (list
          (etaf-node 'text (list :font-family mono :color faint) (list num-str))
          (etaf-node 'text (list :font-family mono :color sig-col :font-weight 'bold)
                     (list (concat sig " ")))
          (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'word)
                     code-nodes)))))))

(defun etaf-doc-widgets--diff-split-body (ctx ops old-title new-title old-runs new-runs)
  "Build side-by-side paired diff body View."
  (let ((paired (etaf-doc-widget-diff-pair-rows ops))
        (line (etaf-doc-ctx-hairline ctx))
        (ok-fg (etaf-doc-ctx-accent ctx 'success))
        (del-fg (etaf-doc-ctx-accent ctx 'danger)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0))
     (cons
      (etaf-node
       'flex (list :width 'stretch :border-bottom line)
       (list
        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1
                              :padding '((lh 0) (ch 2)) :border-right line)
                   (list (etaf-node 'text (list :color del-fg) (list old-title))))
        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :padding '((lh 0) (ch 2)))
                   (list (etaf-node 'text (list :color ok-fg) (list new-title))))))
      (mapcar
       (lambda (pair)
         (let ((lbg (etaf-doc-widgets--diff-cell-bg ctx (car pair)))
               (rbg (etaf-doc-widgets--diff-cell-bg ctx (cdr pair))))
           (etaf-node
            'flex (list :width 'stretch :align-items 'stretch)
            (list
             (etaf-node 'box (append (list :flex-basis '(ch 0) :flex-grow 1 :border-right line)
                                     (when lbg (list :background-color lbg)))
                        (list (etaf-doc-widgets--diff-cell-view
                               ctx (car pair) 'left old-runs new-runs t)))
             (etaf-node 'box (append (list :flex-basis '(ch 0) :flex-grow 1)
                                     (when rbg (list :background-color rbg)))
                        (list (etaf-doc-widgets--diff-cell-view
                               ctx (cdr pair) 'right old-runs new-runs t)))))))
       paired)))))

(defun etaf-doc-widget-diff-view (ctx spec)
  "Render paired/unified LCS `diff' widget View in CTX from plist SPEC.
SPEC keys: `:title', `:old-title', `:new-title', `:old-lines', `:new-lines',
`:old-lang', `:new-lang'."
  (let* ((title (or (plist-get spec :title) "代码变更"))
         (old-title (or (plist-get spec :old-title) "旧实现"))
         (new-title (or (plist-get spec :new-title) "新实现"))
         (old-lines (plist-get spec :old-lines))
         (new-lines (plist-get spec :new-lines))
         (runs-fn (etaf-doc-ctx-code-runs-fn ctx))
         (old-runs (and (functionp runs-fn)
                        (funcall runs-fn ctx old-lines (plist-get spec :old-lang))))
         (new-runs (and (functionp runs-fn)
                        (funcall runs-fn ctx new-lines (plist-get spec :new-lang))))
         (ops (etaf-doc-widget-diff-ops old-lines new-lines))
         (adds (cl-count 'add ops :key #'car))
         (dels (cl-count 'del ops :key #'car))
         (avail (etaf-doc-ctx-available-width ctx))
         (pref (etaf-doc-ctx-state ctx :mode (or (etaf-doc-ctx-attr ctx :mode) 'side)))
         (split-p (and (eq pref 'side) (>= avail 72)))
         (ok-fg (etaf-doc-ctx-accent ctx 'success))
         (del-fg (etaf-doc-ctx-accent ctx 'danger))
         (muted (etaf-doc-ctx-muted ctx))
         (line (etaf-doc-ctx-hairline ctx)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0) :translate 'no
                   :border line
                   :background-color (etaf-doc-ctx-surface ctx 'raised))
     (list
      (etaf-node
       'flex (list :width 'stretch :align-items 'center :column-gap '(ch 1)
                   :padding '((lh 0) (ch 2)) :border-bottom line)
       (list
        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :min-width '(ch 12)
                              :wrap-mode 'word)
                   (list (etaf-node 'text (list :font-weight 'bold) (list title))
                         (etaf-node 'text (list :color ok-fg :font-weight 'bold)
                                    (list (format " +%d" adds)))
                         (etaf-node 'text (list :color del-fg :font-weight 'bold)
                                    (list (format " -%d" dels)))))
        (etaf-node 'flex (list :flex-shrink 0 :align-items 'center :column-gap '(ch 1))
                   (list
                    (etaf-doc-ctx-pill ctx "并排" split-p
                                       (lambda () (etaf-doc-ctx-set-state ctx :mode 'side))
                                       "并排对齐视图")
                    (etaf-doc-ctx-pill ctx "统一" (not split-p)
                                       (lambda () (etaf-doc-ctx-set-state ctx :mode 'unified))
                                       "单列统一视图")))))
      (if split-p
          (etaf-doc-widgets--diff-split-body ctx ops old-title new-title old-runs new-runs)
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0))
         (append
          (when (and (eq pref 'side) (< avail 72))
            (list (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 2))
                                        :border-bottom line)
                             (list (etaf-node 'text (list :color muted)
                                              '("窄窗自动切换为统一视图"))))))
          (mapcar (lambda (op)
                    (etaf-doc-widgets--diff-cell-view ctx op 'unified old-runs new-runs nil))
                  ops))))))))

;;; ---------------------------------------------------------------------------
;;; 2. Pros-Cons & Demo
;;; ---------------------------------------------------------------------------

(defun etaf-doc-widgets--pros-cons-pane (label fg bg body side-p)
  "Build one side of a `pros-cons' comparison View."
  (etaf-node
   'column
   (append
    (list :item-gap '(lh 0) :background-color bg
          :border-left (list '(px 3) 'solid fg)
          :padding '((lh 1) (ch 2)))
    (if side-p
        (list :flex-basis '(ch 0) :flex-grow 1 :width 'stretch :min-width '(ch 0))
      (list :width 'stretch)))
   (delq nil
         (list (etaf-node 'text (list :color fg :font-weight 'bold) (list label))
               (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil)
               body))))

(defun etaf-doc-widget-pros-cons-view (ctx spec)
  "Render borderless equal-height `pros-cons' comparison View from SPEC.
SPEC keys: `:title', `:pro-title', `:con-title', `:pro-body-fn', `:con-body-fn',
`:has-pro', `:has-con'."
  (let* ((title (plist-get spec :title))
         (avail (etaf-doc-ctx-available-width ctx))
         (side-p (>= avail 68))
         (col-w (if side-p (max 16 (- (/ (- avail 2) 2) 5)) (max 16 (- avail 5))))
         (ok-fg (etaf-doc-ctx-accent ctx 'success))
         (ok-bg (or (etaf-doc-ctx-accent ctx 'success t) (etaf-doc-ctx-surface ctx 'raised)))
         (bad-fg (etaf-doc-ctx-accent ctx 'danger))
         (bad-bg (or (etaf-doc-ctx-accent ctx 'danger t) (etaf-doc-ctx-surface ctx 'raised)))
         (pro-pane (when (plist-get spec :has-pro)
                     (etaf-doc-widgets--pros-cons-pane
                      (concat "✓ " (or (plist-get spec :pro-title) "优势"))
                      ok-fg ok-bg (funcall (plist-get spec :pro-body-fn) col-w) side-p)))
         (con-pane (when (plist-get spec :has-con)
                     (etaf-doc-widgets--pros-cons-pane
                      (concat "× " (or (plist-get spec :con-title) "局限"))
                      bad-fg bad-bg (funcall (plist-get spec :con-body-fn) col-w) side-p)))
         (panes (delq nil (list pro-pane con-pane)))
         (body (if side-p
                   (etaf-node 'flex (list :width 'stretch :column-gap '(ch 2)
                                          :align-items 'stretch)
                              panes)
                 (etaf-node 'column (list :width 'stretch :item-gap '(lh 1)) panes))))
    (if title
        (etaf-node 'column (list :width 'stretch :item-gap '(lh 0))
                   (list (etaf-node 'text (list :font-weight 'bold) (list title))
                         (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil)
                         body))
      body)))

(defun etaf-doc-widget-demo-view (ctx spec)
  "Render `demo' live preview canvas + collapsible source footer from SPEC.
SPEC keys: `:title', `:raw-source', `:lang', `:toggle-help', `:copy-help'."
  (let* ((title (or (plist-get spec :title) (etaf-doc-ctx-attr ctx :title) "效果预览"))
         (open (etaf-doc-ctx-state ctx :open (etaf-doc-ctx-attr ctx :open)))
         (raw (or (plist-get spec :raw-source) ""))
         (lang (or (plist-get spec :lang) "markdown"))
         (inner-ctx (etaf-doc-ctx-narrow-by ctx 4))
         (body (etaf-doc-ctx-content inner-ctx))
         (muted (etaf-doc-ctx-muted ctx))
         (line (etaf-doc-ctx-hairline ctx))
         (code-fn (etaf-doc-ctx-code-view-fn ctx)))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0) :border line)
     (delq nil
           (list
            (etaf-node 'box (list :width 'stretch :padding '((lh 1) (ch 2)))
                       (when body (list body)))
            (etaf-node
             'flex (list :width 'stretch :align-items 'center :column-gap '(ch 2)
                         :padding '((lh 0) (ch 2))
                         :background-color (etaf-doc-ctx-surface ctx 'raised)
                         :border-top line)
             (list
              (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1
                                    :min-width '(ch 10) :wrap-mode 'word)
                         (list (etaf-node 'text (list :color muted) (list title))))
              (etaf-node 'flex (list :flex-shrink 0 :align-items 'center :column-gap '(ch 2))
                         (list
                          (etaf-doc-ctx-leaf-button
                           ctx (if open "收起源码" "查看源码")
                           (lambda () (etaf-doc-ctx-set-state ctx :open (not open)))
                           :help (or (plist-get spec :toggle-help) "展开或收起源码"))
                          (etaf-doc-ctx-leaf-button
                           ctx "复制"
                           (lambda ()
                             (kill-new raw)
                             (message "已复制演示源码"))
                           :help (or (plist-get spec :copy-help) "复制演示源码"))))))
            (when open
              (etaf-node 'box (list :width 'stretch
                                    :background-color (etaf-doc-ctx-surface ctx 'sunken)
                                    :border-top line)
                         (when (functionp code-fn)
                           (list (funcall code-fn ctx raw lang nil))))))))))

;;; ---------------------------------------------------------------------------
;;; 3. L1 Living-Doc Widgets: include, code-ref, symbol, project-tree,
;;;    git-log, git-diff, run
;;; ---------------------------------------------------------------------------

(defun etaf-doc-widget-include-view (ctx data)
  "Render `include' source snippet card for asset DATA in CTX."
  (or (etaf-doc-widgets--asset-notice ctx data "等待载入源码…")
      (let* ((rel (plist-get data :rel))
             (title (or (etaf-doc-ctx-attr ctx :title) rel))
             (sline (or (plist-get data :start-line) 1))
             (eline (or (plist-get data :end-line) sline))
             (meta (format "L%d–L%d" sline eline)))
        (etaf-doc-widgets--source-card
         ctx title meta (plist-get data :content) (plist-get data :lang)
         sline (plist-get data :path)))))

(defun etaf-doc-widget-code-ref-view (ctx data)
  "Render `code-ref' symbol/line source card for asset DATA in CTX."
  (or (etaf-doc-widgets--asset-notice ctx data "等待定位源码符号…")
      (let* ((rel (plist-get data :rel))
             (sym (plist-get data :symbol))
             (sline (or (plist-get data :start-line) 1))
             (eline (or (plist-get data :end-line) sline))
             (title (or (etaf-doc-ctx-attr ctx :title) rel))
             (meta (if sym
                       (format "%s · L%d–L%d" sym sline eline)
                     (format "L%d–L%d" sline eline))))
        (etaf-doc-widgets--source-card
         ctx title meta (plist-get data :content) (plist-get data :lang)
         sline (plist-get data :path)))))

(defun etaf-doc-widget-symbol-view (ctx data)
  "Render live Emacs `symbol' API card for asset DATA in CTX."
  (or (etaf-doc-widgets--asset-notice ctx data "正在查询 Emacs 符号…")
      (let* ((mono (etaf-doc-ctx-mono ctx))
             (accent (etaf-doc-ctx-accent ctx 'primary))
             (muted (etaf-doc-ctx-muted ctx))
             (name (or (plist-get data :name) ""))
             (kind (or (plist-get data :kind) "符号"))
             (sig (plist-get data :signature))
             (val (plist-get data :value))
             (doc (plist-get data :doc))
             (keys (plist-get data :keys))
             (file (plist-get data :file))
             (readable (or (plist-get data :readable)
                           (and (stringp file) (file-readable-p file))))
             (rel-file (or (plist-get data :rel-file)
                           (and file (file-name-nondirectory file))))
             (missing (plist-get data :missing))
             (open-sym (etaf-doc-ctx-open-symbol-fn ctx))
             (open-file (etaf-doc-ctx-open-file-fn ctx))
             (meta-parts
              (delq nil
                    (list (when rel-file (format "定义于 %s" rel-file))
                          (when keys (format "按键 %s" (string-join keys " / ")))))))
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0)
                       :background-color (etaf-doc-ctx-surface ctx 'raised)
                       :border-left (list '(px 3) 'solid
                                          (if missing (etaf-doc-ctx-accent ctx 'warning) accent))
                       :padding '((lh 1) (ch 2)))
         (delq nil
               (list
                (etaf-node
                 'flex (list :width 'stretch :align-items 'center :column-gap '(ch 2))
                 (delq nil
                       (list
                        (etaf-node 'text (list :font-family mono :font-weight 'bold)
                                   (list (format "ƒ %s" name)))
                        (etaf-node 'text (list :color muted) (list kind))
                        (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                        (when (and (not missing) (functionp open-sym))
                          (etaf-doc-ctx-leaf-button
                           ctx "查看文档" (lambda () (funcall open-sym name))
                           :role 'link :help (format "打开 %s 的 *Help* 文档" name)))
                        (when (and file readable (functionp open-file))
                          (etaf-doc-ctx-leaf-button
                           ctx "跳源码" (lambda () (funcall open-file file 1))
                           :role 'link :help file)))))
                (when (or sig val)
                  (etaf-node 'box (list :width 'stretch :margin-top '(lh 0))
                             (list (etaf-node 'text (list :font-family mono :color accent)
                                              (list (or sig (format "= %s" val)))))))
                (when doc
                  (etaf-node 'box (list :width 'stretch :margin-top '(lh 1) :wrap-mode 'word)
                             (list (etaf-node 'text nil (list doc)))))
                (when meta-parts
                  (etaf-node 'box (list :width 'stretch :margin-top '(lh 1))
                             (list (etaf-node 'text (list :color muted)
                                              (list (string-join meta-parts " · "))))))))))))

(defun etaf-doc-widgets--ptree-label (ctx name abs fold-key dir-p collapsed
                                          clickable mono accent ink muted hover open-fn)
  "Build label View for one `project-tree' entry."
  (let ((display-dir (if (string-suffix-p "/" name) name (concat name "/"))))
    (cond
     (dir-p
      (etaf-node 'text
                 (append
                  (list :font-family mono :color accent :font-weight 'bold
                        :role 'button :tab-index 0 :pointer 'hand
                        :help-echo (if collapsed "展开目录" "折叠目录")
                        :on-press (lambda ()
                                    (etaf-doc-ctx-set-state ctx fold-key (not collapsed))))
                  (when hover (list :hover-style (list :background-color hover))))
                 (list (concat (if collapsed "▸ " "▾ ") display-dir))))
     ((and clickable (functionp open-fn))
      (etaf-node 'text
                 (append
                  (list :font-family mono :color ink
                        :role 'link :tab-index 0 :pointer 'hand
                        :help-echo (format "打开 %s" abs)
                        :on-press (lambda () (funcall open-fn abs nil)))
                  (when hover (list :hover-style (list :background-color hover))))
                 (list name)))
     (t
      (etaf-node 'text (list :font-family mono :color muted) (list name))))))

(defun etaf-doc-widgets--ptree-rows (ctx items prefix clickable)
  "Render recursive `project-tree' ITEMS under PREFIX in CTX."
  (let* ((count (length items))
         (mono (etaf-doc-ctx-mono ctx))
         (accent (etaf-doc-ctx-accent ctx 'primary))
         (ink (etaf-doc-ctx-ink ctx))
         (muted (etaf-doc-ctx-muted ctx))
         (faint (etaf-doc-ctx-faint ctx))
         (hover (etaf-doc-ctx-hover-fill ctx 'soft))
         (open-fn (etaf-doc-ctx-open-file-fn ctx))
         (rows nil))
    (cl-loop for item in items for idx from 0 for last = (= idx (1- count)) do
             (let* ((name (plist-get item :name))
                    (abs (plist-get item :path))
                    (rel (or (plist-get item :rel) abs name))
                    (dir-p (or (plist-get item :dir-p) (plist-get item :dir)))
                    (kids (plist-get item :children))
                    (fold-key (cons 'ptree-fold rel))
                    (collapsed (and dir-p (etaf-doc-ctx-state ctx fold-key nil)))
                    (guide (concat prefix (if last "└─ " "├─ ")))
                    (label (etaf-doc-widgets--ptree-label
                            ctx name abs fold-key dir-p collapsed clickable
                            mono accent ink muted hover open-fn)))
               (push (etaf-node 'flex (list :width 'stretch)
                                (list (etaf-node 'text (list :font-family mono :color faint)
                                                 (list guide))
                                      label))
                     rows)
               (when (and dir-p kids (not collapsed))
                 (dolist (r (etaf-doc-widgets--ptree-rows
                             ctx kids (concat prefix (if last "   " "│  ")) clickable))
                   (push r rows)))))
    (nreverse rows)))

(defun etaf-doc-widget-project-tree-view (ctx data)
  "Render live workspace `project-tree' card for asset DATA in CTX."
  (or (etaf-doc-widgets--asset-notice ctx data "正在扫描目录…")
      (let* ((title (or (etaf-doc-ctx-attr ctx :title) (plist-get data :rel) "."))
             (items (or (plist-get data :items) (plist-get data :entries)))
             (clickable (etaf-doc-ctx-attr ctx :clickable))
             (muted (etaf-doc-ctx-muted ctx))
             (line (etaf-doc-ctx-hairline ctx)))
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0) :translate 'no
                       :border line
                       :background-color (etaf-doc-ctx-surface ctx 'raised))
         (list
          (etaf-node
           'flex (list :width 'stretch :align-items 'center :column-gap '(ch 2)
                       :padding '((lh 0) (ch 2)) :border-bottom line)
           (list
            (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1
                                  :min-width '(ch 12) :wrap-mode 'word)
                       (list (etaf-node 'text (list :font-weight 'bold) (list title))))
            (etaf-node 'box (list :flex-shrink 0)
                       (list (etaf-node 'text (list :color muted)
                                        (list (if clickable
                                                  "点击目录折叠 · 点击文件直达"
                                                "点击目录折叠")))))))
          (etaf-node
           'column (list :width 'stretch :item-gap '(lh 0) :padding '((lh 1) (ch 2)))
           (append
            (if items
                (etaf-doc-widgets--ptree-rows ctx items "" clickable)
              (list (etaf-node 'text (list :color muted) (list "（空目录）"))))
            (when (plist-get data :truncated)
              (list (etaf-node 'text (list :color muted)
                               (list "…（条目过多，已按上限截断）")))))))))))

(defun etaf-doc-widget-git-log-view (ctx data)
  "Render borderless editorial `git-log' commit list for asset DATA in CTX."
  (or (etaf-doc-widgets--asset-notice ctx data "正在读取提交历史…")
      (let ((title (etaf-doc-ctx-attr ctx :title))
            (commits (plist-get data :commits))
            (mono (etaf-doc-ctx-mono ctx))
            (accent (etaf-doc-ctx-accent ctx 'primary))
            (muted (etaf-doc-ctx-muted ctx))
            (line (etaf-doc-ctx-hairline ctx)))
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0) :translate 'no)
         (append
          (when title
            (list (etaf-node 'text (list :font-weight 'bold) (list title))
                  (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil)))
          (if (null commits)
              (list (etaf-node 'text (list :color muted) (list "（暂无提交记录）")))
            (cl-loop for c in commits for idx from 0
                     collect
                     (etaf-node
                      'flex (list :width 'stretch :align-items 'start :column-gap '(ch 2)
                                  :border-top (when (= idx 0) line)
                                  :border-bottom line)
                      (delq nil
                            (list
                             (etaf-node 'box (list :width '(ch 8) :flex-shrink 0)
                                        (list (etaf-node 'text (list :font-family mono :color accent)
                                                         (list (or (plist-get c :hash) "")))))
                             (etaf-node 'box (list :width '(ch 11) :flex-shrink 0)
                                        (list (etaf-node 'text (list :font-family mono :color muted)
                                                         (list (or (plist-get c :date) "")))))
                             (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1 :wrap-mode 'word)
                                        (list (etaf-node 'text nil
                                                         (list (or (plist-get c :subject) "")))))
                             (when-let* ((au (plist-get c :author)))
                               (etaf-node 'text (list :color muted) (list au)))))))))))))

(defun etaf-doc-widget-git-diff-view (ctx data &optional default-title)
  "Render colorized `git-diff' card for asset DATA in CTX."
  (or (etaf-doc-widgets--asset-notice ctx data "正在读取 git diff…")
      (let* ((mono (etaf-doc-ctx-mono ctx))
             (ok-fg (etaf-doc-ctx-accent ctx 'success))
             (del-fg (etaf-doc-ctx-accent ctx 'danger))
             (accent (etaf-doc-ctx-accent ctx 'primary))
             (muted (etaf-doc-ctx-muted ctx))
             (ok-bg (or (etaf-doc-ctx-color ctx :ok-soft) (etaf-doc-ctx-surface ctx 'raised)))
             (del-bg (or (etaf-doc-ctx-color ctx :danger-soft) (etaf-doc-ctx-surface ctx 'raised)))
             (line-rule (etaf-doc-ctx-hairline ctx))
             (title (or (etaf-doc-ctx-attr ctx :title)
                        default-title
                        (format "git diff%s"
                                (if-let* ((r (plist-get data :range))) (concat " " r) ""))))
             (content (plist-get data :content))
             (lines (or (plist-get data :lines)
                        (when (and (stringp content) (not (string-blank-p content)))
                          (split-string content "\n"))))
             (empty (or (plist-get data :empty) (null lines))))
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0) :translate 'no
                       :border line-rule
                       :background-color (etaf-doc-ctx-surface ctx 'raised))
         (list
          (etaf-node 'box (list :width 'stretch :padding '((lh 0) (ch 2))
                                :border-bottom line-rule)
                     (list (etaf-node 'text (list :font-weight 'bold) (list title))))
          (if empty
              (etaf-node 'box (list :width 'stretch :padding '((lh 1) (ch 2)))
                         (list (etaf-node 'text (list :color muted)
                                          (list "（工作区干净，无未提交差异）"))))
            (etaf-node
             'column (list :width 'stretch :item-gap '(lh 0))
             (mapcar
              (lambda (ln)
                (let* ((add (and (string-prefix-p "+" ln) (not (string-prefix-p "+++" ln))))
                       (del (and (string-prefix-p "-" ln) (not (string-prefix-p "---" ln))))
                       (hunk (string-prefix-p "@@" ln))
                       (bg (cond (add ok-bg) (del del-bg) (t nil)))
                       (fg (cond (add ok-fg) (del del-fg) (hunk accent) (t nil))))
                  (etaf-node 'box (list :width 'stretch :background-color bg
                                        :padding '((lh 0) (ch 2)) :wrap-mode 'word)
                             (list (etaf-node 'text (list :font-family mono :color fg)
                                              (list (if (string-empty-p ln) " " ln)))))))
              lines))))))))

(defun etaf-doc-widgets--run-output-view (ctx res status mono ok-fg bad-fg muted
                                              line-rule gate-note)
  "Render sunken output strip for executed Runbook result RES."
  (when (and res (plist-get res :lines))
    (let ((out-fg (if (eq status 'ok) ok-fg bad-fg)))
      (etaf-node
       'column (list :width 'stretch :item-gap '(lh 0)
                     :background-color (etaf-doc-ctx-surface ctx 'sunken)
                     :border-top line-rule
                     :padding '((lh 1) (ch 2)))
       (append
        (mapcar
         (lambda (entry)
           (let ((txt (if (stringp entry) entry (or (plist-get entry :message) ""))))
             (etaf-node 'text (list :font-family mono :color out-fg) (list txt))))
         (plist-get res :lines))
        (list
         (etaf-node 'box (list :width 'stretch :margin-top '(lh 1))
                    (list (etaf-node
                           'text (list :color muted)
                           (list (or gate-note
                                     "安全门禁：仅显式点击触发，默认经 minibuffer 确认后执行")))))))))))

(defun etaf-doc-widget-run-view (ctx spec)
  "Render explicit-gate Runbook `run' card in CTX from plist SPEC.
SPEC keys: `:title', `:cmd', `:lang', `:cwd', `:result', `:gate-note',
`:empty-error', `:disabled-p', `:disabled-text'."
  (let* ((title (or (plist-get spec :title) (etaf-doc-ctx-attr ctx :title) "运行命令"))
         (cmd (string-trim (or (plist-get spec :cmd) "")))
         (lang (or (plist-get spec :lang) "sh"))
         (cwd (or (plist-get spec :cwd) (etaf-doc-ctx-attr ctx :cwd)))
         (res (plist-get spec :result))
         (status (plist-get res :status))
         (disabled-p (plist-get spec :disabled-p))
         (mono (etaf-doc-ctx-mono ctx))
         (ok-fg (etaf-doc-ctx-accent ctx 'success))
         (bad-fg (etaf-doc-ctx-accent ctx 'danger))
         (muted (etaf-doc-ctx-muted ctx))
         (line-rule (etaf-doc-ctx-hairline ctx))
         (run-fn (etaf-doc-ctx-run-command-fn ctx))
         (code-fn (etaf-doc-ctx-code-view-fn ctx))
         (status-node
          (pcase status
            ('running (etaf-node 'text (list :color muted) (list "执行中…")))
            ('ok (etaf-node 'text (list :color ok-fg)
                            (list (format "exit %s · %.1fs"
                                          (or (plist-get res :exit) 0)
                                          (or (plist-get res :duration) 0.0)))))
            ('error (etaf-node 'text (list :color bad-fg)
                               (list (format "exit %s · %.1fs"
                                             (or (plist-get res :exit) "?")
                                             (or (plist-get res :duration) 0.0)))))
            (_ nil)))
         (action-node
          (cond
           (disabled-p
            (etaf-node 'text (list :color muted)
                       (list (or (plist-get spec :disabled-text) "执行已禁用"))))
           ((eq status 'running) nil)
           ((and (not (string-empty-p cmd)) (functionp run-fn))
            (etaf-doc-ctx-leaf-button
             ctx (if (and res (plist-get res :lines)) "▶ 重新运行" "▶ 运行")
             (lambda () (funcall run-fn cmd cwd))
             :bold t :help (format "执行：%s" cmd))))))
    (etaf-node
     'column (list :width 'stretch :item-gap '(lh 0) :translate 'no
                   :border line-rule
                   :background-color (etaf-doc-ctx-surface ctx 'raised))
     (delq nil
           (list
            (etaf-node
             'flex (list :width 'stretch :align-items 'center :column-gap '(ch 2)
                         :padding '((lh 0) (ch 2)) :border-bottom line-rule)
             (delq nil
                   (list
                    (etaf-node 'text (list :font-weight 'bold) (list (format "$ %s" title)))
                    (etaf-node 'box (list :flex-basis '(ch 0) :flex-grow 1) nil)
                    status-node
                    action-node)))
            (if (string-empty-p cmd)
                (etaf-doc-widget-notice
                 (etaf-doc-ctx-palette ctx)
                 (or (plist-get spec :empty-error) "run 容器需要包含一个命令代码块")
                 'danger)
              (when (functionp code-fn) (funcall code-fn ctx cmd lang nil)))
            (etaf-doc-widgets--run-output-view
             ctx res status mono ok-fg bad-fg muted line-rule
             (plist-get spec :gate-note)))))))

(provide 'etaf-doc-widgets-live)
;;; etaf-doc-widgets-live.el ends here
