;;; etaf-doc-catalog-base.el --- Shared context & extraction helpers for catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Shared `etaf-doc-ctx' resolution and format-agnostic child/text/list/tree/chat
;; extractors used by `etaf-doc-catalog-containers' and
;; `etaf-doc-catalog-widgets'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-theme)
(require 'etaf-doc-ctx)
(require 'etaf-doc-registry)

(defun etaf-doc-catalog--node-text (hooks node)
  "Extract plain inline text from NODE using HOOKS `:inline-text' or fallbacks."
  (let ((inline-fn (plist-get hooks :inline-text)))
    (cond
     ((stringp node) node)
     ((and (functionp inline-fn) node) (or (funcall inline-fn node) ""))
     ((and (consp node) (keywordp (car node)))
      (or (plist-get node :text)
          (plist-get node :raw-content)
          (let ((attrs (plist-get node :attrs)))
            (and (listp attrs) (plist-get attrs :text)))
          (mapconcat (lambda (c) (etaf-doc-catalog--node-text hooks c))
                     (plist-get node :children) "\n")
          ""))
     (t ""))))

(defun etaf-doc-catalog--paint-plist-node (registry hooks palette width
                                                    state-tbl node)
  "Paint a standalone plist NODE through REGISTRY using PALETTE and HOOKS."
  (cond
   ((null node) nil)
   ((stringp node) (etaf-node 'text nil (list node)))
   ((and (consp node) (not (keywordp (car node))) (symbolp (car node)))
    node)
   ((and (consp node) (keywordp (car node)))
    (let* ((ntype (plist-get node :type))
           (def (and ntype (etaf-doc-registry-get registry ntype))))
      (cond
       ((and def (plist-get def :view))
        (let ((ctx (etaf-doc-catalog--build-plist-ctx
                    registry hooks node palette width state-tbl)))
          (funcall (plist-get def :view) ctx)))
       ((or (plist-get node :text) (plist-get node :raw-content))
        (etaf-node 'text nil (list (etaf-doc-catalog--node-text hooks node))))
       ((plist-get node :children)
        (etaf-doc-catalog--render-plist-nodes
         registry hooks palette width state-tbl (plist-get node :children)))
       (t nil))))
   (t nil)))

(defun etaf-doc-catalog--render-plist-nodes (registry hooks palette width
                                                      state-tbl nodes)
  "Render list of plist NODES vertically using REGISTRY and HOOKS."
  (let ((render-fn (plist-get hooks :render-children)))
    (if (functionp render-fn)
        (funcall render-fn nodes)
      (let ((views (delq nil
                         (mapcar (lambda (n)
                                   (etaf-doc-catalog--paint-plist-node
                                    registry hooks palette width state-tbl n))
                                 nodes))))
        (cond
         ((null views) nil)
         ((= (length views) 1) (car views))
         (t (etaf-node 'column (list :width 'stretch :item-gap '(lh 1))
                       views)))))))

(defun etaf-doc-catalog--build-plist-ctx (registry hooks node palette
                                                   &optional width state-tbl)
  "Build a standalone `etaf-doc-ctx' for plist NODE registered in REGISTRY."
  (let* ((pal (or palette (cdr (assq 'light etaf-doc-theme-palettes))))
         (st (or state-tbl (make-hash-table :test #'equal)))
         (ident (or (plist-get node :id) (sxhash node))))
    (etaf-doc-ctx-make
     :palette pal
     :node node
     :type (plist-get node :type)
     :identity ident
     :width (or width 88)
     :attr-fn (lambda (key &optional child)
                (etaf-doc-registry-resolve-attr
                 registry (or child node) key (when child node)))
     :children-fn (lambda (&optional child)
                    (let ((target (or child node)))
                      (and (consp target) (keywordp (car target))
                           (plist-get target :children))))
     :render-fn (lambda (c nodes)
                  (etaf-doc-catalog--render-plist-nodes
                   registry hooks pal (etaf-doc-ctx-available-width c) st nodes))
     :paint-node-fn (lambda (c child)
                      (etaf-doc-catalog--paint-plist-node
                       registry hooks pal (etaf-doc-ctx-available-width c)
                       st child))
     :for-node-fn (lambda (c child &optional w)
                    (etaf-doc-catalog--build-plist-ctx
                     registry hooks child pal
                     (or w (etaf-doc-ctx-available-width c)) st))
     :state-get-fn (lambda (k &optional default)
                     (gethash (cons ident k) st default))
     :state-set-fn (lambda (k v) (puthash (cons ident k) v st) v)
     :code-view-fn (lambda (_c text _lang &optional _start)
                     (etaf-node 'text nil (list (or text ""))))
     :follow-link-fn (or (plist-get hooks :follow-link) #'ignore))))

(defun etaf-doc-catalog--ensure-ctx (registry hooks env)
  "Resolve ENV into `(CTX . RAW-ENV)' using HOOKS `:ctx-fn' or plist adapter."
  (cond
   ((etaf-doc-ctx-p env) (cons env env))
   ((functionp (plist-get hooks :ctx-fn))
    (cons (funcall (plist-get hooks :ctx-fn) env) env))
   ((and (consp env) (keywordp (car env)) (plist-member env :node))
    (cons (etaf-doc-catalog--build-plist-ctx
           registry hooks (plist-get env :node)
           (plist-get env :palette) (plist-get env :width)
           (plist-get env :state))
          env))
   ((and (consp env) (keywordp (car env)) (plist-member env :type))
    (cons (etaf-doc-catalog--build-plist-ctx registry hooks env nil) env))
   (t
    (error "Catalog view expected an etaf-doc-ctx, :ctx-fn, or node plist: %S"
           env))))

(defun etaf-doc-catalog--split-colon (text)
  "Split TEXT on first ASCII or fullwidth colon into `(KEY . VALUE)'."
  (let ((s (string-trim (or text ""))))
    (if (string-match "\\`\\([^：:]+\\)[：:][ \t]*\\(.*\\)\\'" s)
        (let ((k (match-string 1 s))
              (v (match-string 2 s)))
          (cons (string-trim k) (string-trim v)))
      (cons s ""))))

(defun etaf-doc-catalog--child-type (child)
  "Return symbolic type of CHILD node when CHILD is a plist."
  (and (consp child) (keywordp (car child)) (plist-get child :type)))

(defun etaf-doc-catalog--list-items (hooks raw-env ctx)
  "Extract flat plain-text list item strings for CTX via HOOKS or children."
  (if-let* ((fn (plist-get hooks :list-items-fn)))
      (funcall fn raw-env ctx)
    (let ((out nil))
      (dolist (ch (etaf-doc-ctx-children ctx))
        (cond
         ((stringp ch) (push ch out))
         ((eq (etaf-doc-catalog--child-type ch) 'list)
          (dolist (li (or (etaf-doc-ctx-children ctx ch) (plist-get ch :items)))
            (push (or (etaf-doc-ctx-attr ctx :text li)
                      (etaf-doc-catalog--node-text hooks li))
                  out)))
         ((eq (etaf-doc-catalog--child-type ch) 'list-item)
          (push (or (etaf-doc-ctx-attr ctx :text ch)
                    (etaf-doc-catalog--node-text hooks ch))
                out))))
      (if out
          (nreverse out)
        (let ((raw (etaf-doc-catalog--node-text hooks (etaf-doc-ctx-node ctx))))
          (when (and (stringp raw) (not (string-blank-p raw)))
            (mapcar (lambda (l)
                      (replace-regexp-in-string "\\`[ \t]*[-+*][ \t]+" "" l))
                    (split-string raw "\n" t "[ \t]+"))))))))

(defun etaf-doc-catalog--block-children (hooks raw-env ctx want-type)
  "Return children of CTX matching WANT-TYPE via HOOKS or default filter."
  (if-let* ((fn (plist-get hooks :block-children-fn)))
      (funcall fn raw-env ctx want-type)
    (let ((kids (etaf-doc-ctx-children ctx)))
      (or (cl-remove-if-not
           (lambda (c) (eq (etaf-doc-catalog--child-type c) want-type))
           kids)
          kids))))

(defun etaf-doc-catalog--parse-log-line (line)
  "Parse log LINE into `(:time :level :message)' plist."
  (let ((s (string-trim (or line ""))))
    (cond
     ((string-match
       "\\`\\[\\([^]]+\\)\\][ \t]+\\([A-Za-z]+\\)[ \t]+\\(.*\\)\\'" s)
      (let ((t-str (match-string 1 s))
            (l-str (match-string 2 s))
            (m-str (match-string 3 s)))
        (list :time t-str :level (upcase l-str) :message m-str)))
     ((string-match
       "\\`\\([^ \t]+\\)[ \t]+\\([A-Za-z]+\\)[ \t]+\\(.*\\)\\'" s)
      (let ((t-str (match-string 1 s))
            (l-str (match-string 2 s))
            (m-str (match-string 3 s)))
        (list :time t-str :level (upcase l-str) :message m-str)))
     (t (list :time "" :level "INFO" :message s)))))

(defun etaf-doc-catalog--parse-status-keys (keys-str)
  "Parse statusbar KEYS-STR into `((KEY . LABEL) ...)' pairs."
  (when (and (stringp keys-str) (not (string-blank-p keys-str)))
    (let ((sep (if (string-match-p "[·|;]" keys-str) "[·,|;]+" "[,，]+")))
      (delq nil
            (mapcar
             (lambda (part)
               (let ((item (string-trim part)))
                 (unless (string-empty-p item)
                   (cond
                    ((string-search ":" item)
                     (let ((i (string-search ":" item)))
                       (cons (string-trim (substring item 0 i))
                             (string-trim (substring item (1+ i))))))
                    ((string-search "=" item)
                     (let ((i (string-search "=" item)))
                       (cons (string-trim (substring item 0 i))
                             (string-trim (substring item (1+ i))))))
                    (t (cons item ""))))))
             (split-string keys-str sep t))))))

(defun etaf-doc-catalog--walk-list-tree (hooks ctx items)
  "Convert nested list-item NODES into `etaf-doc-node-file-tree-view' forest."
  (mapcar
   (lambda (it)
     (let ((sub (cl-remove-if-not
                 (lambda (n) (eq (etaf-doc-catalog--child-type n) 'list-item))
                 (etaf-doc-ctx-children ctx it))))
       (list :text (or (etaf-doc-ctx-attr ctx :text it)
                       (etaf-doc-catalog--node-text hooks it))
             :strong (and (consp it) (plist-get it :strong))
             :children (etaf-doc-catalog--walk-list-tree hooks ctx sub))))
   items))

(defun etaf-doc-catalog--parse-indented-tree (raw)
  "Parse indented RAW lines into `etaf-doc-node-file-tree-view' forest."
  (let ((entries nil))
    (dolist (line (split-string (or raw "") "\n" t))
      (when (string-match "\\`\\([ \t]*\\)\\(?:[-+*][ \t]+\\)?\\(.*\\)\\'" line)
        (let* ((raw-ws (match-string 1 line))
               (raw-body (match-string 2 line))
               (ws (replace-regexp-in-string "\t" "  " raw-ws))
               (body (string-trim raw-body)))
          (unless (string-empty-p body)
            (push (cons (length ws) body) entries)))))
    (setq entries (nreverse entries))
    (cl-labels
        ((take (min-ind)
           (let ((acc nil))
             (while (and entries (>= (caar entries) min-ind))
               (let* ((cur (pop entries))
                      (ind (car cur))
                      (sub (when (and entries (> (caar entries) ind))
                             (take (caar entries)))))
                 (push (list :text (cdr cur) :children sub) acc)))
             (nreverse acc))))
      (take 0))))

(defun etaf-doc-catalog--default-file-tree (hooks raw-env ctx)
  "Extract `file-tree' forest via HOOKS, nested list items, or indented text."
  (if-let* ((fn (plist-get hooks :file-tree-fn)))
      (funcall fn raw-env ctx)
    (let ((kids (etaf-doc-ctx-children ctx)))
      (if (and kids (eq (etaf-doc-catalog--child-type (car kids)) 'list))
          (etaf-doc-catalog--walk-list-tree
           hooks ctx (etaf-doc-ctx-children ctx (car kids)))
        (etaf-doc-catalog--parse-indented-tree
         (etaf-doc-catalog--node-text hooks (etaf-doc-ctx-node ctx)))))))

(defun etaf-doc-catalog--chat-from-children (hooks ctx kids)
  "Build `chat' items from structured child nodes KIDS."
  (let ((items nil)
        (current nil))
    (cl-flet ((flush ()
                (when current
                  (push (list :kind 'message
                              :name (nth 0 current)
                              :self (nth 1 current)
                              :view (etaf-doc-ctx-render
                                     ctx (nreverse (nth 2 current))))
                        items)
                  (setq current nil))))
      (dolist (ch kids)
        (let ((txt (string-trim (etaf-doc-catalog--node-text hooks ch))))
          (cond
           ((string-match "\\`{:\\(.+\\)}\\'" txt)
            (let ((d (match-string 1 txt)))
              (flush)
              (push (list :kind 'date :text d) items)))
           ((string-match "\\`{\\(.+\\)}\\'" txt)
            (let ((who (match-string 1 txt)))
              (flush)
              (setq current (list (unless (equal who ".") who)
                                  (equal who ".") nil))))
           (current
            (setcar (nthcdr 2 current) (cons ch (nth 2 current)))))))
      (flush)
      (nreverse items))))

(defun etaf-doc-catalog--chat-from-raw (raw)
  "Build `chat' items from raw marker text RAW."
  (let ((items nil) (sender nil) (self-p nil) (buf nil))
    (cl-flet ((flush-raw ()
                (when buf
                  (push (list :kind 'message
                              :name (unless self-p sender)
                              :self self-p
                              :view (etaf-node
                                     'text nil
                                     (list (string-join (nreverse buf) "\n"))))
                        items)
                  (setq buf nil))))
      (dolist (line (split-string (or raw "") "\n"))
        (let ((tr (string-trim line)))
          (cond
           ((string-match "\\`{:\\(.+\\)}\\'" tr)
            (let ((d (match-string 1 tr)))
              (flush-raw)
              (push (list :kind 'date :text d) items)))
           ((equal tr "{.}")
            (flush-raw) (setq sender nil self-p t))
           ((string-match "\\`{\\([^}]+\\)}\\'" tr)
            (let ((who (match-string 1 tr)))
              (flush-raw) (setq sender who self-p nil)))
           ((not (string-empty-p tr)) (push tr buf)))))
      (flush-raw)
      (nreverse items))))

(defun etaf-doc-catalog--default-chat-items (hooks raw-env ctx)
  "Extract `chat' items via HOOKS or `{:date}' / `{sender}' / `{.}' markers."
  (if-let* ((fn (plist-get hooks :chat-items-fn)))
      (funcall fn raw-env ctx)
    (let ((kids (etaf-doc-ctx-children ctx)))
      (if kids
          (etaf-doc-catalog--chat-from-children hooks ctx kids)
        (etaf-doc-catalog--chat-from-raw
         (etaf-doc-catalog--node-text hooks (etaf-doc-ctx-node ctx)))))))

(provide 'etaf-doc-catalog-base)
;;; etaf-doc-catalog-base.el ends here
