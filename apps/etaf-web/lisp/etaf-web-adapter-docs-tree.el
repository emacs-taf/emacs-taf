;;; etaf-web-adapter-docs-tree.el --- Docs engine detection & sidebar tree extraction -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Documentation engine detection, sidebar discovery, chapter tree extraction,
;; and prev/next resolution for the Tier 2 Docs adapter in `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'url-parse)
(require 'etaf-web-compile)
(require 'etaf-web-cache)
(require 'etaf-web-router)

(defconst etaf-web-docs--wide-breakpoint 104
  "Viewport width in columns at or above which the sidebar docks alongside text.")

(defconst etaf-web-docs--default-sidebar-cols 30
  "Default docked sidebar width in character columns.")

(defconst etaf-web-docs--min-sidebar-cols 20
  "Minimum docked sidebar width in character columns.")

(defconst etaf-web-docs--generator-patterns
  '(("starlight" . "Starlight")
    ("vitepress" . "VitePress")
    ("docusaurus" . "Docusaurus")
    ("mkdocs" . "MkDocs")
    ("sphinx" . "Sphinx")
    ("mdbook" . "mdBook")
    ("gitbook" . "GitBook")
    ("vuepress" . "VuePress")
    ("antora" . "Antora")
    ("fumadocs" . "Fumadocs")
    ("nextra" . "Nextra")
    ("texinfo" . "Texinfo")
    ("makeinfo" . "Texinfo"))
  "Alist mapping lowercased generator substrings to display engine names.")

(defconst etaf-web-docs--sidebar-class-regexp
  (concat
   "\\(?:\\`\\|[-_]\\)"
   "\\(?:sidebar\\|vpsidebar\\|sphinxsidebar\\|theme-doc-sidebar\\|wy-nav-side\\|"
   "md-sidebar\\|book-summary\\|docs-sidebar\\|sl-sidebar\\|doc-sidebar\\)"
   "\\(?:\\'\\|[-_]\\)")
  "Class/id pattern matching documentation primary navigation sidebars.")

(defconst etaf-web-docs--right-toc-regexp
  "right-sidebar\\|on-this-page\\|table-of-contents\\|page-toc\\|\\`toc\\'"
  "Class/id/aria pattern excluding right-hand in-page TOC panels.")

(defconst etaf-web-docs--sidebar-skip-classes
  '("md:sl-hidden" "sl-hidden" "mobile-preferences" "social-icons"
    "theme-toggle" "language-select" "sr-only" "visually-hidden"
    "screen-reader-text")
  "Classes inside sidebar containers holding utility chrome, not chapters.")

;;; ---------------------------------------------------------------------------
;;; Detection & sidebar tree extraction
;;; ---------------------------------------------------------------------------

(defun etaf-web-docs--detect-engine (dom)
  "Return matched documentation engine name from DOM `<meta generator>', or nil."
  (cl-loop for gen in (etaf-web--meta-generators dom)
           for low = (downcase gen)
           for hit = (cl-find-if (lambda (pair)
                                   (string-match-p (regexp-quote (car pair)) low))
                                 etaf-web-docs--generator-patterns)
           when hit return (cdr hit)))

(defun etaf-web-docs--same-host-p (u1 u2)
  "Return non-nil when HTTP(S) URLs U1 and U2 share the same host (or both file)."
  (let ((h1 (car (etaf-web--url-parts u1)))
        (h2 (car (etaf-web--url-parts u2))))
    (and (stringp h1) (stringp h2) (not (string-empty-p h1))
         (equal (downcase h1) (downcase h2)))))

(defun etaf-web-docs--normalize-doc-url (href base-url)
  "Resolve HREF against BASE-URL for docs navigation, dropping `#fragment'."
  (when-let* ((resolved (etaf-web--resolve-url href base-url)))
    (unless (string-prefix-p "#" resolved)
      (let ((hash (string-match "#" resolved)))
        (etaf-web--normalize-url
         (if hash (substring resolved 0 hash) resolved))))))

(defconst etaf-web-docs--framework-sidebar-class-regexp
  (concat
   "\\(?:\\`\\|[-_]\\)"
   "\\(?:vpsidebar\\|sphinxsidebar\\|theme-doc-sidebar\\|wy-nav-side\\|"
   "md-sidebar\\|book-summary\\|docs-sidebar\\|sl-sidebar\\|"
   "doc-sidebar\\|td-sidebar\\|nextra-sidebar\\|nd-docs-layout\\)"
   "\\(?:\\'\\|[-_]\\)")
  "Class/id pattern matching explicit documentation-framework sidebars.")

(defconst etaf-web-docs--non-docs-nav-regexp
  (concat "drawer-menu-overlay\\|wp-block-template-part\\|mobile-menu\\|"
          "site-nav\\|global-nav\\|header-nav\\|main-navigation\\|main-nav")
  "Class/id pattern excluding global site/drawer navigation chrome.")

(defun etaf-web-docs--framework-sidebar-p (node)
  "Return non-nil when DOM NODE carries an explicit docs-framework sidebar token."
  (when (etaf-web--node-p node)
    (let ((id (downcase (or (etaf-web--attr node 'id) ""))))
      (or (string-match-p etaf-web-docs--framework-sidebar-class-regexp id)
          (cl-some (lambda (tok)
                     (string-match-p etaf-web-docs--framework-sidebar-class-regexp tok))
                   (etaf-web--class-tokens node))))))

(defun etaf-web-docs--docs-url-signal-p (url)
  "Return non-nil when URL host or path structurally indicates documentation."
  (let* ((parsed (ignore-errors (url-generic-parse-url url)))
         (host (downcase (or (and parsed (url-host parsed)) "")))
         (path (downcase (or (and parsed (car (url-path-and-query parsed))) ""))))
    (or (string-match-p
         "\\`\\(?:docs\\|doc\\|developer\\|developers\\|learn\\|manual\\|wiki\\|guide\\)\\."
         host)
        (string-match-p
         "/\\(?:docs\\|doc\\|guide\\|guides\\|wiki\\|learn\\|manual\\|handbook\\|reference\\|api\\|library\\|views\\|workers\\|runtime\\|concepts\\|tutorial\\|book\\)\\(?:/\\|\\'\\)"
         path))))

(defun etaf-web-docs--sidebar-candidate-p (node)
  "Return non-nil when DOM NODE looks like a primary documentation sidebar."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(nav aside div)))
    (let* ((tokens (etaf-web--class-tokens node))
           (cls (downcase (or (etaf-web--attr node 'class) "")))
           (id (downcase (or (etaf-web--attr node 'id) "")))
           (aria (downcase (or (etaf-web--attr node 'aria-label) "")))
           (combined (concat cls " " id " " aria))
           (tag (dom-tag node))
           (token-hit (or (string-match-p etaf-web-docs--sidebar-class-regexp id)
                          (cl-some (lambda (tok)
                                     (string-match-p etaf-web-docs--sidebar-class-regexp tok))
                                   tokens)))
           (div-has-nav (or (not (eq tag 'div))
                            (and (not (string-match-p "project-description" combined))
                                 (etaf-web--find-first
                                  node (lambda (n) (memq (dom-tag n) '(nav ul ol details))))))))
      (and (not (string-match-p etaf-web-docs--right-toc-regexp combined))
           (not (string-match-p etaf-web-docs--non-docs-nav-regexp combined))
           div-has-nav
           (or token-hit
               (and (eq tag 'nav)
                    (string-match-p
                     "sidebar\\|docs\\|manual\\|guide\\|documentation\\|chapters"
                     aria)))))))

(defun etaf-web-docs--language-link-p (node)
  "Return non-nil when DOM anchor NODE is a site locale/language switch link."
  (when (and (etaf-web--node-p node) (eq (dom-tag node) 'a))
    (let ((classes (etaf-web--class-list node))
          (hreflang (etaf-web--attr node 'hreflang)))
      (or (and (stringp hreflang) (not (string-empty-p (string-trim hreflang))))
          (cl-some (lambda (c)
                     (member c '("language-link" "lang-link" "locale-link")))
                   classes)))))

(defun etaf-web-docs--skip-utility-node-p (node)
  "Return non-nil when DOM NODE is non-chapter utility chrome inside a sidebar."
  (when (etaf-web--node-p node)
    (let ((classes (etaf-web--class-list node)))
      (or (equal (downcase (or (etaf-web--attr node 'aria-hidden) "")) "true")
          (cl-some (lambda (c) (member c etaf-web-docs--sidebar-skip-classes))
                   classes)))))

(defun etaf-web-docs--extract-lang-switch (sidebar base-url)
  "Extract optional language-switch plist `(:label :url)' from SIDEBAR, or nil."
  (when-let* ((a (etaf-web--find-first sidebar #'etaf-web-docs--language-link-p))
              (norm (etaf-web-docs--normalize-doc-url (etaf-web--attr a 'href) base-url))
              (lbl (etaf-web--clean-text a)))
    (when (and (not (string-empty-p lbl))
               (etaf-web-docs--same-host-p norm base-url)
               (not (equal norm (etaf-web--normalize-url base-url))))
      (list :label lbl :url norm))))

(defun etaf-web-docs--count-internal-links (node base-url)
  "Count distinct same-host chapter links inside DOM NODE relative to BASE-URL."
  (let ((seen (make-hash-table :test #'equal)))
    (dolist (a (etaf-web--find-all node (lambda (n) (eq (dom-tag n) 'a))))
      (unless (etaf-web-docs--language-link-p a)
        (when-let* ((norm (etaf-web-docs--normalize-doc-url
                           (etaf-web--attr a 'href) base-url))
                    (txt (etaf-web--clean-text a)))
          (when (and (not (string-empty-p txt))
                     (etaf-web-docs--same-host-p norm base-url)
                     (not (string-match-p "/search\\b.*[?]" norm)))
            (puthash norm t seen)))))
    (hash-table-count seen)))

(defun etaf-web-docs--structural-sidebar-p (node base-url)
  "Return non-nil when DOM NODE is a structural docs sidebar outside main prose.
Recognizes `<aside>' or `<nav>' panels that lack framework-specific `sidebar'
classes (e.g. hand-crafted or utility-CSS docs/wikis) when they hold a
multi-group chapter tree (`>= 2' `<details>' or `<ul>'/`<ol>' groups) with at
least 8 distinct same-host page links."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(aside nav)))
    (let* ((cls (downcase (or (etaf-web--attr node 'class) "")))
           (id (downcase (or (etaf-web--attr node 'id) "")))
           (aria (downcase (or (etaf-web--attr node 'aria-label) "")))
           (combined (concat cls " " id " " aria)))
      (when (not (string-match-p etaf-web-docs--right-toc-regexp combined))
        (let ((groups (length (etaf-web--find-all
                               node (lambda (n)
                                      (memq (dom-tag n) '(details ul ol)))))))
          (and (>= groups 2)
               (>= (etaf-web-docs--count-internal-links node base-url) 8)))))))

(defun etaf-web-docs--find-structural-sidebars (dom base-url)
  "Collect structural sidebar `<aside>'/`<nav>' nodes in DOM for BASE-URL.
Excludes nodes nested inside `<header>', `<footer>', `<main>' or `<article>'."
  (when (etaf-web--find-first dom (lambda (n) (memq (dom-tag n) '(main article))))
    (let ((acc nil))
      (cl-labels
          ((walk (n)
             (when (etaf-web--node-p n)
               (let ((tag (dom-tag n)))
                 (cond
                  ((memq tag '(header footer main article)) nil)
                  ((etaf-web-docs--structural-sidebar-p n base-url)
                   (push n acc))
                  (t (dolist (c (dom-children n)) (walk c))))))))
        (walk dom))
      (nreverse acc))))

(defun etaf-web-docs--find-class-sidebars (dom)
  "Collect class/aria sidebar candidates in DOM outside `<header>' and `<footer>'."
  (let ((acc nil))
    (cl-labels
        ((walk (n)
           (when (etaf-web--node-p n)
             (let ((tag (dom-tag n)))
               (cond
                ((memq tag '(header footer)) nil)
                ((etaf-web-docs--sidebar-candidate-p n)
                 (push n acc)
                 (dolist (c (dom-children n)) (walk c)))
                (t (dolist (c (dom-children n)) (walk c))))))))
      (walk dom))
    (nreverse acc)))

(defun etaf-web-docs--find-sidebar (dom base-url)
  "Return the best primary sidebar DOM element in DOM for BASE-URL, or nil."
  (let ((best nil)
        (best-score 0)
        (candidates (or (etaf-web-docs--find-class-sidebars dom)
                        (etaf-web-docs--find-structural-sidebars dom base-url))))
    (dolist (cand candidates)
      (let* ((count (etaf-web-docs--count-internal-links cand base-url))
             (tag-bonus (if (memq (dom-tag cand) '(nav aside)) 4 0))
             (fw-bonus (if (etaf-web-docs--framework-sidebar-p cand) 20 0))
             (score (+ count tag-bonus fw-bonus)))
        (when (and (>= count 4) (> score best-score))
          (setq best cand best-score score))))
    best))

(defun etaf-web-docs--direct-label (node)
  "Extract direct label text from NODE excluding nested list descendants."
  (let ((parts nil))
    (dolist (c (dom-children node))
      (cond
       ((stringp c)
        (let ((s (string-trim (etaf-web--collapse-ws c))))
          (unless (string-empty-p s) (push s parts))))
       ((and (etaf-web--node-p c)
             (not (etaf-web-docs--skip-utility-node-p c))
             (memq (dom-tag c) '(span strong b p h2 h3 h4 h5 label summary a))
             (not (etaf-web--find-first c (lambda (x) (memq (dom-tag x) '(ul ol))))))
        (let ((s (etaf-web--clean-text c)))
          (unless (string-empty-p s) (push s parts))))))
    (string-trim (mapconcat #'identity (nreverse parts) " "))))

(defun etaf-web-docs--li-sublists (node)
  "Return nested list/details/wrapper children inside `<li>' NODE."
  (cl-loop for c in (dom-children node)
           when (and (etaf-web--node-p c)
                     (not (etaf-web-docs--skip-utility-node-p c)))
           append
           (cond
            ((memq (dom-tag c) '(ul ol details)) (list c))
            ((and (memq (dom-tag c) '(nav div))
                  (etaf-web--find-first
                   c (lambda (x) (memq (dom-tag x) '(ul ol details)))))
             (list c))
            (t nil))))

(defun etaf-web-docs--tree-next-key (acc)
  "Allocate next unique chapter key string from accumulator plist ACC."
  (let ((n (1+ (plist-get acc :counter))))
    (plist-put acc :counter n)
    (format "doc-%d" n)))

(defun etaf-web-docs--tree-make-leaf (acc label norm ancestry)
  "Record leaf entry `(LABEL NORM ANCESTRY)' in ACC and return leaf plist."
  (let ((seen (plist-get acc :seen-urls))
        (base-url (plist-get acc :base-url)))
    (unless (or (string-empty-p label)
                (gethash norm seen)
                (not (etaf-web-docs--same-host-p norm base-url)))
      (puthash norm t seen)
      (let* ((key (etaf-web-docs--tree-next-key acc))
             (is-active (equal norm (plist-get acc :cur-norm))))
        (puthash key norm (plist-get acc :key-to-url))
        (plist-put acc :leaves
                   (cons (list :key key :label label :url norm :ancestry ancestry)
                         (plist-get acc :leaves)))
        (when is-active
          (plist-put acc :active-key key)
          (plist-put acc :active-ancestry ancestry))
        (list :key key :label label)))))

(defun etaf-web-docs--walk-details (n ancestry acc)
  "Walk `<details>' sidebar node N under ANCESTRY into ACC; return list of items."
  (let* ((sum (cl-find-if (lambda (c) (and (etaf-web--node-p c) (eq (dom-tag c) 'summary)))
                          (dom-children n)))
         (dl (and sum (etaf-web-docs--direct-label sum)))
         (title (cond ((and dl (not (string-empty-p dl))) dl)
                      (sum (etaf-web--clean-text sum))
                      (t "")))
         (rest (cl-remove sum (dom-children n) :count 1 :test #'eq))
         (gkey (etaf-web-docs--tree-next-key acc))
         (kids (etaf-web-docs--walk-nodes rest (cons (cons gkey title) ancestry) acc)))
    (cond
     ((and (not (string-empty-p title)) kids)
      (list (list :key gkey :label title :children kids)))
     (kids kids))))

(defun etaf-web-docs--walk-section (n ancestry acc)
  "Walk `<section>' sidebar node N under ANCESTRY into ACC; return list of items."
  (let* ((sublists (cl-remove-if-not
                    (lambda (c)
                      (and (etaf-web--node-p c)
                           (memq (dom-tag c) '(ul ol details nav))))
                    (dom-children n)))
         (heading-node
          (and sublists
               (cl-loop for c in (dom-children n)
                        when (and (etaf-web--node-p c) (not (memq c sublists)))
                        for h = (etaf-web--find-first
                                 c (lambda (x) (memq (dom-tag x) '(h2 h3 h4 h5))))
                        when h return h)))
         (title (and heading-node (etaf-web--clean-text heading-node))))
    (if (and title (not (string-empty-p title)) sublists)
        (let* ((gkey (etaf-web-docs--tree-next-key acc))
               (kids (etaf-web-docs--walk-nodes sublists (cons (cons gkey title) ancestry) acc)))
          (when kids
            (list (list :key gkey :label title :children kids))))
      (etaf-web-docs--walk-nodes (dom-children n) ancestry acc))))

(defun etaf-web-docs--walk-li (n ancestry acc)
  "Walk `<li>' sidebar node N under ANCESTRY into ACC; return list of items."
  (let* ((base-url (plist-get acc :base-url))
         (sublists (etaf-web-docs--li-sublists n))
         (first-a (cl-find-if (lambda (c)
                                (and (etaf-web--node-p c)
                                     (eq (dom-tag c) 'a)
                                     (not (etaf-web-docs--language-link-p c))))
                              (dom-children n)))
         (all-as (unless sublists
                   (etaf-web--find-all
                    n (lambda (x)
                        (and (eq (dom-tag x) 'a)
                             (not (etaf-web-docs--language-link-p x)))))))
         (nested-a (or first-a (car all-as))))
    (cond
     (sublists
      (let* ((title (etaf-web-docs--direct-label n))
             (gkey (etaf-web-docs--tree-next-key acc))
             (next-anc (if (string-empty-p title)
                           ancestry
                         (cons (cons gkey title) ancestry)))
             (self-leaf
              (when first-a
                (when-let* ((norm (etaf-web-docs--normalize-doc-url
                                   (etaf-web--attr first-a 'href) base-url))
                            (lbl (etaf-web--clean-text first-a)))
                  (etaf-web-docs--tree-make-leaf acc lbl norm next-anc))))
             (kids (etaf-web-docs--walk-nodes sublists next-anc acc))
             (all-kids (if self-leaf (cons self-leaf kids) kids)))
        (cond
         ((and (not (string-empty-p title)) all-kids)
          (list (list :key gkey :label title :children all-kids)))
         (all-kids all-kids))))
     ((> (length all-as) 1)
      (etaf-web-docs--walk-nodes (dom-children n) ancestry acc))
     (nested-a
      (when-let* ((norm (etaf-web-docs--normalize-doc-url
                         (etaf-web--attr nested-a 'href) base-url))
                  (lbl (etaf-web--clean-text nested-a))
                  (leaf (etaf-web-docs--tree-make-leaf acc lbl norm ancestry)))
        (list leaf))))))

(defun etaf-web-docs--walk-nodes (nodes ancestry acc)
  "Recursively extract sidebar tree items from NODES under ANCESTRY into ACC."
  (let ((out nil)
        (base-url (plist-get acc :base-url)))
    (dolist (n nodes)
      (when (and (etaf-web--node-p n)
                 (not (etaf-web-docs--skip-utility-node-p n)))
        (let ((tag (dom-tag n))
              (produced nil))
          (cond
           ((eq tag 'details)
            (setq produced (etaf-web-docs--walk-details n ancestry acc)))
           ((eq tag 'section)
            (setq produced (etaf-web-docs--walk-section n ancestry acc)))
           ((memq tag '(ul ol))
            (setq produced (etaf-web-docs--walk-nodes (dom-children n) ancestry acc)))
           ((eq tag 'li)
            (setq produced (etaf-web-docs--walk-li n ancestry acc)))
           ((eq tag 'a)
            (unless (etaf-web-docs--language-link-p n)
              (when-let* ((norm (etaf-web-docs--normalize-doc-url
                                 (etaf-web--attr n 'href) base-url))
                          (dl (etaf-web-docs--direct-label n))
                          (lbl (if (string-empty-p dl) (etaf-web--clean-text n) dl))
                          (leaf (etaf-web-docs--tree-make-leaf acc lbl norm ancestry)))
                (setq produced (list leaf)))))
           ((memq tag '(script style svg template noscript button input select form))
            nil)
           (t
            (setq produced (etaf-web-docs--walk-nodes (dom-children n) ancestry acc))))
          (dolist (item produced)
            (push item out)))))
    (nreverse out)))

(defun etaf-web-docs--extract-tree (sidebar base-url)
  "Extract chapter tree and metadata from SIDEBAR relative to BASE-URL.
Preserves full untruncated labels so live sidebar resizing reveals titles
without loss, and excludes mobile utility/language chrome from chapters."
  (let* ((acc (list :counter 0
                    :base-url base-url
                    :cur-norm (etaf-web--normalize-url base-url)
                    :key-to-url (make-hash-table :test #'equal)
                    :seen-urls (make-hash-table :test #'equal)
                    :leaves nil
                    :active-key nil
                    :active-ancestry nil))
         (lang-switch (etaf-web-docs--extract-lang-switch sidebar base-url))
         (items (etaf-web-docs--walk-nodes (dom-children sidebar) nil acc))
         (ordered-leaves (nreverse (plist-get acc :leaves)))
         (active-ancestry (plist-get acc :active-ancestry))
         (expanded (delq nil (mapcar #'car active-ancestry)))
         (breadcrumb (nreverse (delq nil (mapcar #'cdr active-ancestry)))))
    (when (and (null expanded) items (plist-get (car items) :children))
      (setq expanded (list (plist-get (car items) :key))))
    (list :items items
          :key-to-url (plist-get acc :key-to-url)
          :leaves ordered-leaves
          :active-key (plist-get acc :active-key)
          :expanded expanded
          :breadcrumb breadcrumb
          :lang-switch lang-switch)))

(defun etaf-web-docs--resolve-prev-next (dom leaves active-key base-url)
  "Return `(PREV . NEXT)' chapter plists `(:label :url)' from DOM or LEAVES."
  (let ((prev nil)
        (next nil))
    (dolist (a (etaf-web--find-all
                dom (lambda (n)
                      (and (memq (dom-tag n) '(a link))
                           (member (downcase (or (etaf-web--attr n 'rel) ""))
                                   '("prev" "previous" "next"))))))
      (let* ((rel (downcase (or (etaf-web--attr a 'rel) "")))
             (norm (etaf-web-docs--normalize-doc-url (etaf-web--attr a 'href) base-url))
             (raw-lbl (or (let ((t1 (etaf-web--clean-text a)))
                            (and (not (string-empty-p t1)) t1))
                          (etaf-web--attr a 'title)))
             (lbl (and raw-lbl
                       (string-trim
                        (replace-regexp-in-string
                         "\\`\\(?:Previous\\|Next\\|上一页\\|下一页\\|上一章\\|下一章\\)[[:space:]:：·-]+\\(.+\\)\\'"
                         "\\1" raw-lbl)))))
        (when (and norm (etaf-web-docs--same-host-p norm base-url))
          (cond
           ((and (member rel '("prev" "previous")) (not prev))
            (setq prev (list :label (or lbl "上一章") :url norm)))
           ((and (equal rel "next") (not next))
            (setq next (list :label (or lbl "下一章") :url norm)))))))
    ;; Fall back to adjacent leaves in the extracted sidebar tree.
    (when (and active-key (or (null prev) (null next)))
      (let ((idx (cl-position active-key leaves
                              :key (lambda (l) (plist-get l :key))
                              :test #'equal)))
        (when idx
          (when (and (null prev) (> idx 0))
            (let ((p (nth (1- idx) leaves)))
              (setq prev (list :label (plist-get p :label)
                               :url (plist-get p :url)))))
          (when (and (null next) (< (1+ idx) (length leaves)))
            (let ((n (nth (1+ idx) leaves)))
              (setq next (list :label (plist-get n :label)
                               :url (plist-get n :url))))))))
    (cons prev next)))

(defun etaf-web-docs--match-html-p (url _headers _html dom)
  "Return non-nil when DOM is a documentation page with a sidebar chapter tree."
  (when (and dom (etaf-web--http-url-p url))
    (let* ((engine (etaf-web-docs--detect-engine dom))
           (sidebar (etaf-web-docs--find-sidebar dom url)))
      (and sidebar
           (or engine
               (and (>= (etaf-web-docs--count-internal-links sidebar url) 5)
                    (or (etaf-web-docs--framework-sidebar-p sidebar)
                        (etaf-web-docs--docs-url-signal-p url)
                        (let ((tr (etaf-web-docs--extract-tree sidebar url)))
                          (and (plist-get tr :active-key)
                               (>= (length (plist-get tr :leaves)) 6))))))))))


(provide 'etaf-web-adapter-docs-tree)
;;; etaf-web-adapter-docs-tree.el ends here
