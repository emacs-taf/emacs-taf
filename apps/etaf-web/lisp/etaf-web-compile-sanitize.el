;;; etaf-web-compile-sanitize.el --- DOM helpers, URL safety, sanitization & metadata -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Leaf DOM helpers, URL resolution, HTML sanitization, front-matter metadata
;; extraction, and container/callout classification predicates for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)

(define-error 'etaf-web-error "ETAF Web error")

(defconst etaf-web--compiler-version "20"
  "Version tag folded into page cache keys.")

(defvar etaf-web--preserve-comments nil
  "When non-nil, keep comment containers for dedicated discussion pages.")

(defconst etaf-web--drop-tags
  '(script style noscript iframe object embed template svg
           select optgroup option datalist)
  "HTML element tags discarded completely during sanitization.")

(defconst etaf-web--boilerplate-tags
  '(nav footer aside)
  "Landmark tags removed when pruning non-article chrome.")

(defconst etaf-web--boilerplate-roles
  '("navigation" "banner" "contentinfo" "complementary" "search"
    "tooltip" "menu" "dialog" "alertdialog")
  "ARIA roles removed when pruning non-article chrome.")

(defconst etaf-web--boilerplate-token-regexp
  (concat
   "\\`\\(?:"
   "nav\\|navbar\\|navigation\\|nav-panel\\|navpanel\\|node-nav\\|"
   "menu\\|menubar\\|breadcrumb\\|breadcrumbs\\|crumb\\|crumbs\\|"
   "footer\\|site-footer\\|page-footer\\|site-header\\|topbar\\|top-bar\\|"
   "sidebar\\|side-bar\\|aside\\|widget\\|widgets\\|"
   "comment\\|comments\\|comment-list\\|disqus\\|respond\\|"
   "share\\|sharing\\|social\\|social-share\\|share-buttons\\|"
   "ad\\|ads\\|advert\\|advertisement\\|banner\\|promo\\|sponsor\\|sponsored\\|"
   "subscribe\\|subscription\\|newsletter\\|signup\\|sign-up\\|"
   "related\\|related-posts\\|related-articles\\|recommended\\|recommend\\|"
   "cookie\\|cookie-banner\\|popup\\|modal\\|pagination\\|pager\\|"
   "toc\\|table-of-contents"
   "\\)\\'")
  "Class or id tokens identifying non-article page chrome.")

(defconst etaf-web--content-hint-regexp
  "\\`\\(?:article\\|post\\|entry\\|content\\|prose\\|markdown\\|story\\|main\\|doc\\|docs\\|wiki\\|body\\)\\'"
  "Class or id tokens suggesting primary article content.")

(defconst etaf-web--block-tags
  '(address article aside blockquote dd details div dl dt fieldset figcaption
    figure footer form h1 h2 h3 h4 h5 h6 header hgroup hr li main menu nav ol
    p pre search section summary table tbody td tfoot th thead tr ul)
  "HTML tags treated as block-level elements.")

(defconst etaf-web--decodable-image-types
  '("image/png" "image/jpeg" "image/jpg" "image/gif" "image/webp" "image/bmp")
  "MIME types considered directly decodable in Emacs.")

(defconst etaf-web--decodable-image-exts
  '("png" "jpg" "jpeg" "gif" "webp" "bmp")
  "File extensions considered directly decodable in Emacs.")

;;; ---------------------------------------------------------------------------
;;; Pre-parse normalization & DOM helpers
;;; ---------------------------------------------------------------------------

(defun etaf-web--normalize-details-open ()
  "Rewrite bare boolean `open' attributes on `<details ...>' in current buffer.
Emacs's libxml HTML4 parser drops the HTML5 boolean `open' attribute unless it
carries an explicit value, so `<details open>' becomes `<details open=\"open\">'
while keeping quoted strings intact."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search t))
      (while (re-search-forward "<details\\b" nil t)
        (let ((pos (point))
              (in-quote nil)
              (done nil))
          (while (and (not done) (< pos (point-max)))
            (let ((ch (char-after pos)))
              (cond
               (in-quote
                (when (eq ch in-quote)
                  (setq in-quote nil))
                (setq pos (1+ pos)))
               ((memq ch '(?\" ?'))
                (setq in-quote ch
                      pos (1+ pos)))
               ((eq ch ?>)
                (setq done t))
               ((and (memq ch '(?\s ?\t ?\n ?\r))
                     (save-excursion
                       (goto-char pos)
                       (looking-at "\\([ \t\n\r]+open\\)[ \t\n\r/>]")))
                (goto-char (match-end 1))
                (insert "=\"open\"")
                (setq pos (point)))
               (t (setq pos (1+ pos)))))))))))

(defun etaf-web--parse-html (html)
  "Parse HTML string into a DOM tree using built-in libxml."
  (unless (stringp html)
    (signal 'etaf-web-error '("HTML input must be a string")))
  (unless (and (fboundp 'libxml-available-p) (libxml-available-p))
    (signal 'etaf-web-error '("Emacs was built without libxml HTML support")))
  (with-temp-buffer
    (insert html)
    (etaf-web--normalize-details-open)
    (libxml-parse-html-region (point-min) (point-max))))

(defun etaf-web--node-p (node)
  "Return non-nil when NODE is a DOM element cons `(TAG ATTRS . CHILDREN)'."
  (and (consp node) (symbolp (car node))))

(defun etaf-web--attr (node name)
  "Return string value of attribute NAME on DOM NODE, or nil."
  (when (etaf-web--node-p node)
    (let ((cell (assq name (dom-attributes node))))
      (when cell (or (cdr cell) "")))))

(defun etaf-web--class-tokens (node)
  "Return lowercased class and id tokens of DOM NODE."
  (when (etaf-web--node-p node)
    (let ((class (or (etaf-web--attr node 'class) ""))
          (id (or (etaf-web--attr node 'id) "")))
      (append (split-string (downcase class) "[ \t\n\r]+" t)
              (unless (string-empty-p id)
                (list (downcase (string-trim id))))))))

(defun etaf-web--class-list (node)
  "Return lowercased class list of DOM NODE."
  (when (etaf-web--node-p node)
    (split-string (downcase (or (etaf-web--attr node 'class) ""))
                  "[ \t\n\r]+" t)))

(defun etaf-web--collapse-ws (text)
  "Collapse ASCII whitespace runs in TEXT to single spaces."
  (replace-regexp-in-string "[ \t\n\r]+" " " (or text "")))

(defun etaf-web--plain-text (node)
  "Return normalized plain text inside DOM NODE."
  (cond
   ((stringp node) node)
   ((etaf-web--node-p node)
    (if (eq (dom-tag node) 'br)
        " "
      (mapconcat #'etaf-web--plain-text (dom-children node) "")))
   (t "")))

(defun etaf-web--clean-text (node)
  "Return trimmed, whitespace-collapsed plain text of DOM NODE."
  (string-trim (etaf-web--collapse-ws (etaf-web--plain-text node))))

;;; ---------------------------------------------------------------------------
;;; URL safety & resolution
;;; ---------------------------------------------------------------------------

(defun etaf-web--dangerous-url-p (url)
  "Return non-nil when URL uses a disallowed executable or HTML scheme."
  (when (stringp url)
    (let ((clean (downcase
                  (replace-regexp-in-string
                   "[\x00-\x20\x7f]+" "" url))))
      (or (string-prefix-p "javascript:" clean)
          (string-prefix-p "vbscript:" clean)
          (string-prefix-p "data:text/html" clean)
          (string-prefix-p "data:application/xhtml" clean)))))

(defun etaf-web--resolve-url (url base-url)
  "Resolve URL against BASE-URL, keeping `#anchor' and dropping unsafe URLs."
  (let ((trimmed (and (stringp url) (string-trim url))))
    (cond
     ((or (null trimmed) (string-empty-p trimmed)) nil)
     ((etaf-web--dangerous-url-p trimmed) nil)
     ((string-prefix-p "#" trimmed) trimmed)
     ((string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]+:" trimmed) trimmed)
     ((and (stringp base-url) (not (string-empty-p (string-trim base-url))))
      (let ((url-show-status nil)
            (url-proxy-services nil))
        (url-expand-file-name trimmed base-url)))
     (t trimmed))))

;;; ---------------------------------------------------------------------------
;;; Sanitization
;;; ---------------------------------------------------------------------------

(defun etaf-web--sanitize-attrs (attrs)
  "Return ATTRS with event handlers (`on*') and dangerous URLs stripped."
  (let ((result nil))
    (dolist (pair attrs)
      (let* ((key (car pair))
             (name (downcase (symbol-name key)))
             (val (cdr pair)))
        (cond
         ((string-prefix-p "on" name) nil)
         ((and (member name '("href" "src" "srcset" "action" "formaction"))
               (stringp val)
               (etaf-web--dangerous-url-p val))
          nil)
         (t (push pair result)))))
    (nreverse result)))

(defun etaf-web--sr-only-p (node)
  "Return non-nil when DOM NODE is screen-reader-only or edit-section chrome."
  (when (etaf-web--node-p node)
    (let ((classes (etaf-web--class-list node)))
      (cl-some (lambda (c)
                 (member c '("sr-only" "visually-hidden" "screen-reader-text"
                             "screen-reader-only" "sl-sr-only" "a11y-hidden"
                             "mw-editsection" "editsection")))
               classes))))

(defun etaf-web--permalink-anchor-p (node)
  "Return non-nil when DOM NODE is a decorative heading/section permalink marker.
Anchors that wrap substantive heading text (such as VuePress/Theme-Plume
`<a class=\"header-anchor\" href=\"#...\"><span>Heading</span></a>') are kept
so heading compilation preserves the title and unwraps the self-link."
  (when (and (etaf-web--node-p node) (eq (dom-tag node) 'a))
    (let* ((href (string-trim (or (etaf-web--attr node 'href) "")))
           (raw-text (etaf-web--clean-text node))
           (text (string-trim
                  (replace-regexp-in-string "[\u200b\u200c\u200d\ufeff]+" "" raw-text)))
           (classes (etaf-web--class-list node))
           (aria-hidden (equal (downcase
                                (string-trim (or (etaf-web--attr node 'aria-hidden) "")))
                               "true"))
           (has-perm-class
            (cl-some (lambda (c)
                       (member c '("sl-anchor-link" "copiable-link"
                                   "headerlink" "header-anchor"
                                   "anchor-link" "permalink" "hash-link")))
                     classes)))
      (and (string-prefix-p "#" href)
           (or (and (not (string-empty-p text))
                    (string-match-p "\\`[¶§#🔗]+\\'" text))
               (and has-perm-class
                    (or (string-empty-p text)
                        aria-hidden
                        (string-match-p
                         "\\`\\(?:permalink\\(?: to this .*\\)?\\|direct link\\(?: to .*\\)?\\|section titled .*\\|jump to heading\\|link to this .*\\|copy link\\|anchor\\)\\'"
                         (downcase text)))))))))

(defun etaf-web--sanitize-text (text)
  "Strip Private Use Area iconfont glyphs and variation selectors from TEXT.
Preserves standard renderable Unicode emoji and prose characters."
  (replace-regexp-in-string "[\ue000-\uf8ff\ufe0e\ufe0f]+" "" text))

(defun etaf-web--sanitize-dom (node)
  "Return a sanitized copy of DOM NODE, or nil when NODE must be dropped."
  (cond
   ((stringp node) (etaf-web--sanitize-text node))
   ((not (etaf-web--node-p node)) nil)
   (t
    (let ((tag (dom-tag node)))
      (cond
       ((memq tag etaf-web--drop-tags) nil)
       ((eq tag 'comment) nil)
       ((etaf-web--sr-only-p node) nil)
       ((and (eq tag 'a)
             (etaf-web--dangerous-url-p (etaf-web--attr node 'href)))
        nil)
       (t
        (let* ((attrs (etaf-web--sanitize-attrs (dom-attributes node)))
               (children (delq nil (mapcar #'etaf-web--sanitize-dom
                                           (dom-children node))))
               (sanitized (cons tag (cons attrs children))))
          (if (and (eq tag 'a) (etaf-web--permalink-anchor-p sanitized))
              nil
            sanitized))))))))

;;; ---------------------------------------------------------------------------
;;; Front-matter metadata extraction
;;; ---------------------------------------------------------------------------

(defun etaf-web--find-first (node pred)
  "Return the first DOM element in NODE matching PRED, depth-first."
  (when (etaf-web--node-p node)
    (if (funcall pred node)
        node
      (cl-loop for child in (dom-children node)
               for found = (etaf-web--find-first child pred)
               when found return found))))

(defun etaf-web--find-all (node pred)
  "Return all DOM elements in NODE matching PRED in document order."
  (let ((acc nil))
    (cl-labels ((walk (n)
                  (when (etaf-web--node-p n)
                    (when (funcall pred n)
                      (push n acc))
                    (dolist (child (dom-children n))
                      (walk child)))))
      (walk node))
    (nreverse acc)))

(defun etaf-web--meta-content (dom attr-name values)
  "Return first non-empty `content' on `<meta>' whose ATTR-NAME is in VALUES."
  (let ((targets (mapcar #'downcase values)))
    (cl-loop for meta in (etaf-web--find-all
                          dom (lambda (n) (eq (dom-tag n) 'meta)))
             for key = (etaf-web--attr meta attr-name)
             for val = (etaf-web--attr meta 'content)
             when (and key val
                       (member (downcase (string-trim key)) targets)
                       (not (string-empty-p (string-trim val))))
             return (string-trim (etaf-web--collapse-ws val)))))

(defun etaf-web--normalize-date (raw)
  "Normalize ISO 8601 or numeric date RAW to `YYYY-MM-DD' when unambiguous.
Recognizes `YYYY-MM-DD[T ...]', `YYYY/M/D[ ...]', `YYYY.M.D[ ...]' and
year-month `YYYY-MM' / `YYYY/M' (normalized to `YYYY-MM-01').  Unrecognized
strings stay untouched."
  (when (stringp raw)
    (let ((s (string-trim (etaf-web--collapse-ws raw))))
      (cond
       ((string-empty-p s) nil)
       ((string-match
         "\\`\\([0-9]\\{4\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)\\(?:[T ].*\\)?\\'"
         s)
        (let ((y (string-to-number (match-string 1 s)))
              (m (string-to-number (match-string 2 s)))
              (d (string-to-number (match-string 3 s))))
          (if (and (<= 1 m 12) (<= 1 d 31))
              (format "%04d-%02d-%02d" y m d)
            s)))
       ((string-match "\\`\\([0-9]\\{4\\}\\)[-/.]\\([0-9]\\{1,2\\}\\)\\'" s)
        (let ((y (string-to-number (match-string 1 s)))
              (m (string-to-number (match-string 2 s))))
          (if (<= 1 m 12)
              (format "%04d-%02d-01" y m)
            s)))
       (t s)))))

(defun etaf-web--extract-meta (dom main-node base-url)
  "Extract metadata alist from DOM and MAIN-NODE using BASE-URL."
  (let* ((og-title (or (etaf-web--meta-content dom 'property '("og:title"))
                       (etaf-web--meta-content dom 'name '("og:title" "twitter:title"))))
         (title-node (etaf-web--find-first dom (lambda (n) (eq (dom-tag n) 'title))))
         (h1-node (etaf-web--find-first main-node (lambda (n) (eq (dom-tag n) 'h1))))
         (title (or og-title
                    (let ((s (and title-node (etaf-web--clean-text title-node))))
                      (and s (not (string-empty-p s)) s))
                    (let ((s (and h1-node (etaf-web--clean-text h1-node))))
                      (and s (not (string-empty-p s)) s))))
         (canonical-node (etaf-web--find-first
                          dom (lambda (n)
                                (and (eq (dom-tag n) 'link)
                                     (equal (downcase
                                             (string-trim
                                              (or (etaf-web--attr n 'rel) "")))
                                            "canonical")))))
         (raw-url (or (and canonical-node (etaf-web--attr canonical-node 'href))
                      (etaf-web--meta-content dom 'property '("og:url"))
                      base-url))
         (url (and raw-url (etaf-web--resolve-url raw-url base-url)))
         (author-node (etaf-web--find-first
                       main-node
                       (lambda (n)
                         (and (eq (dom-tag n) 'a)
                              (member "author"
                                      (split-string
                                       (downcase (or (etaf-web--attr n 'rel) ""))
                                       "[ \t]+" t))))))
         (author (or (etaf-web--meta-content
                      dom 'name '("author" "dc.creator" "dcterms.creator"))
                     (etaf-web--meta-content dom 'property '("article:author"))
                     (let ((s (and author-node (etaf-web--clean-text author-node))))
                       (and s (not (string-empty-p s)) s))))
         (time-node (etaf-web--find-first
                     main-node (lambda (n) (eq (dom-tag n) 'time))))
         (date (etaf-web--normalize-date
                (or (etaf-web--meta-content
                     dom 'property '("article:published_time" "og:updated_time"))
                    (etaf-web--meta-content
                     dom 'name '("date" "pubdate" "publish-date" "dc.date"))
                    (when time-node
                      (let ((dt (or (etaf-web--attr time-node 'datetime)
                                    (etaf-web--clean-text time-node))))
                        (and dt (not (string-empty-p (string-trim dt)))
                             (string-trim (etaf-web--collapse-ws dt))))))))
         (site (or (etaf-web--meta-content dom 'property '("og:site_name"))
                   (etaf-web--meta-content dom 'name '("application-name" "site_name"))))
         (pairs nil))
    (dolist (item (list (cons "title" title)
                        (cons "url" url)
                        (cons "author" author)
                        (cons "date" date)
                        (cons "site" site)))
      (when (and (cdr item) (not (string-empty-p (cdr item))))
        (push item pairs)))
    (nreverse pairs)))

(defun etaf-web--format-front-matter (meta)
  "Render metadata alist META as a YAML front matter block, or nil."
  (when meta
    (let ((cleaned (mapcar (lambda (pair)
                             (cons (car pair)
                                   (string-trim
                                    (etaf-web--collapse-ws (cdr pair)))))
                           meta)))
      (string-trim-right (etaf-doc-frontmatter-serialize cleaned) "\n"))))

;;; ---------------------------------------------------------------------------
;;; Callout & footnote recognition
;;; ---------------------------------------------------------------------------

(defun etaf-web--callout-kind (node)
  "Return callout container name symbol for DOM NODE, or nil.
Recognizes `role=\"note|alert\"' and common docs callout/admonition classes."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div section aside blockquote p)))
    (let* ((role (downcase (string-trim (or (etaf-web--attr node 'role) ""))))
           (classes (etaf-web--class-list node))
           (has-marker
            (cl-some (lambda (c)
                       (or (member c '("admonition" "callout" "alert" "hint"
                                       "hint-container"
                                       "custom-block" "markdown-alert"))
                           (string-prefix-p "admonition-" c)
                           (string-prefix-p "callout-" c)
                           (string-prefix-p "alert-" c)
                           (string-prefix-p "alert--" c)
                           (string-prefix-p "markdown-alert-" c)
                           (string-prefix-p "theme-admonition" c)))
                     classes))
           (kind
            (cl-loop for c in classes
                     for matched =
                     (cond
                      ((member c '("danger" "error" "alert-danger" "alert--danger"
                                   "admonition-danger" "callout-danger"
                                   "markdown-alert-danger"))
                       'danger)
                      ((member c '("caution" "alert-caution" "alert--caution"
                                   "admonition-caution" "callout-caution"
                                   "markdown-alert-caution"))
                       'caution)
                      ((member c '("warning" "warn" "attention"
                                   "alert-warning" "alert--warning"
                                   "admonition-warning" "callout-warning"
                                   "markdown-alert-warning"))
                       'warning)
                      ((member c '("important" "alert-important" "alert--important"
                                   "admonition-important" "callout-important"
                                   "markdown-alert-important"))
                       'important)
                      ((member c '("tip" "hint" "success"
                                   "alert-tip" "alert--tip"
                                   "alert-success" "alert--success"
                                   "admonition-tip" "callout-tip"
                                   "markdown-alert-tip"))
                       'tip)
                      ((member c '("note" "info"
                                   "alert-note" "alert--note"
                                   "alert-info" "alert--info"
                                   "admonition-note" "admonition-info"
                                   "callout-note" "markdown-alert-note"))
                       'note))
                     when matched return matched)))
      (cond
       ((equal role "alert") (or kind 'warning))
       ((equal role "note") (or kind 'note))
       ((and has-marker kind) kind)
       (has-marker 'note)
       (t nil)))))

(defun etaf-web--footnote-container-p (node)
  "Return non-nil when DOM NODE is a footnote list/section container."
  (when (etaf-web--node-p node)
    (let ((role (downcase (string-trim (or (etaf-web--attr node 'role) ""))))
          (tokens (etaf-web--class-tokens node)))
      (or (member role '("doc-endnotes" "doc-footnotes"))
          (cl-some (lambda (tok)
                     (string-match-p
                      "footnote\\|endnote\\|\\`reflist\\'\\|\\`mw-references-wrap\\'"
                      tok))
                   tokens)
          (and (eq (dom-tag node) 'ol)
               (cl-some (lambda (c)
                          (and (etaf-web--node-p c)
                               (eq (dom-tag c) 'li)
                               (string-match-p
                                "\\`\\(?:fn\\|footnote\\|endnote\\|cite_note\\)"
                                (downcase (or (etaf-web--attr c 'id) "")))))
                        (dom-children node)))))))

;;; ---------------------------------------------------------------------------
;;; Layout container classification helpers
;;; ---------------------------------------------------------------------------

(defconst etaf-web--card-grid-token-regexp
  (concat
   "\\(?:\\`\\|[-_]\\)\\(?:"
   "cards?\\|tiles?\\|grid\\|features?\\|catalog\\|gallery\\|showcase"
   "\\)\\(?:\\'\\|[-_]\\)")
  "Word-bounded class/id tokens suggesting a card-grid container.")

(defconst etaf-web--tabs-token-regexp
  "\\(?:\\`\\|[-_]\\)\\(?:tabs\\|tab-list\\|tablist\\|code-tabs\\)\\(?:\\'\\|[-_]\\)"
  "Word-bounded class/id tokens suggesting a tabbed container.")

(defconst etaf-web--tablist-token-regexp
  "\\(?:\\`\\|[-_]\\)\\(?:tab-list\\|tablist\\|tabs-nav\\|tab-bar\\)\\(?:\\'\\|[-_]\\)"
  "Word-bounded class/id tokens identifying a tab trigger strip.")

(defconst etaf-web--tabpanel-token-regexp
  "\\(?:\\`\\|[-_]\\)\\(?:tabpanel\\|tab-panel\\|tab-pane\\)\\(?:\\'\\|[-_]\\)"
  "Word-bounded class/id tokens identifying a tab panel.")

(defconst etaf-web--steps-token-regexp
  "\\(?:\\`\\|[-_]\\)\\(?:steps\\|stepper\\|how-it-works\\)\\(?:\\'\\|[-_]\\)"
  "Word-bounded class/id tokens identifying a steps container.")

(defconst etaf-web--timeline-token-regexp
  "\\(?:\\`\\|[-_]\\)timeline\\(?:\\'\\|[-_]\\)"
  "Word-bounded class/id tokens identifying a timeline container.")

(defun etaf-web--element-children (node)
  "Return direct DOM element children of NODE."
  (when (etaf-web--node-p node)
    (cl-remove-if-not #'etaf-web--node-p (dom-children node))))

(defun etaf-web--significant-children (node)
  "Return direct children of NODE excluding whitespace-only strings."
  (when (etaf-web--node-p node)
    (cl-remove-if (lambda (c) (and (stringp c) (string-blank-p c)))
                  (dom-children node))))

(defun etaf-web--sole-media-child (node)
  "Return the sole `<img>' or `<picture>' child of NODE, or nil."
  (let ((sig (etaf-web--significant-children node)))
    (when (and (= (length sig) 1)
               (etaf-web--node-p (car sig))
               (memq (dom-tag (car sig)) '(img picture)))
      (car sig))))

(defun etaf-web--grid-style-p (node)
  "Return non-nil when NODE's inline `style' declares CSS Grid columns."
  (let ((style (etaf-web--attr node 'style)))
    (and (stringp style)
         (string-match-p "grid-template-columns" (downcase style)))))

(defun etaf-web--card-grid-class-p (node)
  "Return non-nil when NODE carries a card-grid class/id or CSS Grid style."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div section ul ol)))
    (or (etaf-web--grid-style-p node)
        (cl-some (lambda (tok)
                   (string-match-p etaf-web--card-grid-token-regexp tok))
                 (etaf-web--class-tokens node)))))

(defun etaf-web--tablist-node-p (node)
  "Return non-nil when NODE is a tab trigger strip (`role=tablist' or class)."
  (when (etaf-web--node-p node)
    (let ((role (downcase (string-trim (or (etaf-web--attr node 'role) "")))))
      (or (equal role "tablist")
          (cl-some (lambda (tok)
                     (string-match-p etaf-web--tablist-token-regexp tok))
                   (etaf-web--class-tokens node))))))

(defun etaf-web--tabpanel-node-p (node)
  "Return non-nil when NODE is a tab content panel (`role=tabpanel' or class)."
  (when (etaf-web--node-p node)
    (let ((role (downcase (string-trim (or (etaf-web--attr node 'role) "")))))
      (or (equal role "tabpanel")
          (cl-some (lambda (tok)
                     (string-match-p etaf-web--tabpanel-token-regexp tok))
                   (etaf-web--class-tokens node))))))

(defun etaf-web--tabs-class-p (node)
  "Return non-nil when NODE has a tabs container class/id."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div section)))
    (cl-some (lambda (tok)
               (string-match-p etaf-web--tabs-token-regexp tok))
             (etaf-web--class-tokens node))))

(defun etaf-web--steps-class-p (node)
  "Return non-nil when NODE has a steps/stepper/how-it-works class/id."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div section ol ul)))
    (cl-some (lambda (tok)
               (string-match-p etaf-web--steps-token-regexp tok))
             (etaf-web--class-tokens node))))

(defun etaf-web--timeline-class-p (node)
  "Return non-nil when NODE has a timeline class/id (not an action/meta bar)."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div section ol ul)))
    (let ((tokens (etaf-web--class-tokens node)))
      (and (cl-some (lambda (tok)
                      (string-match-p etaf-web--timeline-token-regexp tok))
                    tokens)
           (not (cl-some (lambda (tok)
                           (string-match-p
                            "action\\|meta\\|footer\\|toolbar\\|stats\\|count"
                            tok))
                         tokens))))))

(defun etaf-web--has-block-child-p (node)
  "Return non-nil when DOM NODE has any block-level descendant."
  (and (etaf-web--node-p node)
       (cl-some (lambda (child)
                  (and (etaf-web--node-p child)
                       (or (memq (dom-tag child) etaf-web--block-tags)
                           (etaf-web--has-block-child-p child))))
                (dom-children node))))

(defun etaf-web--first-content-block (node)
  "Return the first substantive content block DOM node inside NODE, or nil."
  (cond
   ((stringp node)
    (unless (string-blank-p node) node))
   ((not (etaf-web--node-p node)) nil)
   ((etaf-web--footnote-container-p node) nil)
   ((etaf-web--callout-kind node) node)
   (t
    (pcase (dom-tag node)
      ((or 'div 'section 'article 'main 'header 'body 'html 'hgroup 'address 'fieldset)
       (cl-loop for child in (dom-children node)
                for found = (etaf-web--first-content-block child)
                when found return found))
      ('p
       (when (or (not (string-blank-p (etaf-web--plain-text node)))
                 (etaf-web--find-first node
                                       (lambda (n)
                                         (memq (dom-tag n) '(img picture)))))
         node))
      ((or 'h1 'h2 'h3 'h4 'h5 'h6)
       (unless (string-blank-p (etaf-web--plain-text node)) node))
      ((or 'hr 'figure 'details 'table 'pre 'ul 'ol 'dl 'blockquote) node)
      (_ (unless (string-blank-p (etaf-web--plain-text node)) node))))))

(defun etaf-web--sanitize-attr-value (text)
  "Prepare TEXT for a double-quoted `:::' container attribute value."
  (string-trim
   (replace-regexp-in-string
    "\"" "'"
    (etaf-web--collapse-ws (or text "")))))

(defun etaf-web--title-candidates (title)
  "Return TITLE and progressively site-suffix-stripped candidate prefixes."
  (when (and (stringp title) (not (string-blank-p title)))
    (let* ((cur (string-trim (etaf-web--collapse-ws title)))
           (cands (list cur))
           (keep-going t))
      (while keep-going
        (let ((next
               (cond
                ((string-match "\\`\\(.+?\\)[ \t]+[-—–|·][ \t]+[^-—–|·]+\\'" cur)
                 (string-trim (match-string 1 cur)))
                ((string-match "\\`\\(.+?\\)_[^_]+\\'" cur)
                 (string-trim (match-string 1 cur)))
                (t nil))))
          (if (and next (not (string-empty-p next)) (not (equal next cur)))
              (progn
                (push next cands)
                (setq cur next))
            (setq keep-going nil))))
      (nreverse cands))))

(defun etaf-web--heading-matches-title-p (heading title)
  "Return non-nil when HEADING duplicates TITLE (exact, suffix-stripped or prefix)."
  (when (and (stringp heading) (stringp title))
    (let* ((h (string-trim (etaf-web--collapse-ws heading)))
           (cands (etaf-web--title-candidates title)))
      (and (not (string-empty-p h))
           cands
           (or (member h cands)
               (and (>= (length h) 2)
                    (cl-some (lambda (cand) (string-prefix-p h cand))
                             cands)))))))

(defun etaf-web--only-short-kicker-before-p (root target)
  "Return non-nil when content before TARGET inside ROOT is only a short kicker.
Allows a leading eyebrow/tagline (<= 80 chars, no `<p>', headings, lists, code,
tables, quotes or images) ahead of a hero `<h1>' without misclassifying body
headings that follow real prose."
  (let ((chars 0)
        (found nil)
        (disqualified nil))
    (cl-labels
        ((walk (node)
           (unless (or found disqualified)
             (cond
              ((eq node target) (setq found t))
              ((stringp node)
               (let ((s (string-trim (etaf-web--collapse-ws node))))
                 (setq chars (+ chars (length s)))
                 (when (> chars 80) (setq disqualified t))))
              ((not (etaf-web--node-p node)) nil)
              ((etaf-web--footnote-container-p node) nil)
              ((memq (dom-tag node)
                     '(p h1 h2 h3 h4 h5 h6 ul ol pre table blockquote figure img picture))
               (setq disqualified t))
              (t (dolist (c (dom-children node)) (walk c)))))))
      (walk root))
    (and found (not disqualified) (<= chars 80))))

(defun etaf-web--leading-duplicate-h1 (main-node title)
  "Return MAIN-NODE's leading `<h1>' if it duplicates TITLE.
Matches both an immediate first-block `<h1>' and a hero `<h1>' preceded only by
a short eyebrow/kicker label."
  (when (and (stringp title) (not (string-empty-p title)))
    (let ((first (etaf-web--first-content-block main-node)))
      (cond
       ((and (etaf-web--node-p first)
             (eq (dom-tag first) 'h1)
             (etaf-web--heading-matches-title-p
              (etaf-web--clean-text first) title))
        first)
       (t
        (let ((h1 (etaf-web--find-first
                   main-node (lambda (n) (eq (dom-tag n) 'h1)))))
          (when (and h1
                     (etaf-web--heading-matches-title-p
                      (etaf-web--clean-text h1) title)
                     (etaf-web--only-short-kicker-before-p main-node h1))
            h1)))))))

(defun etaf-web--heading-slug (text)
  "Return the anchor slug `etaf-md' generates for heading TEXT."
  (let ((slug (downcase (string-trim (or text "")))))
    (setq slug (replace-regexp-in-string "[^[:alnum:]\u4e00-\u9fff]+" "-" slug))
    (setq slug (replace-regexp-in-string "\\`-+\\|-+\\'" "" slug))
    (if (string-empty-p slug) "section" slug)))

(defun etaf-web--collect-heading-ids (main-node &optional skip-heading)
  "Map HTML heading `id' attributes under MAIN-NODE to `etaf-md' anchor slugs.
SKIP-HEADING, when non-nil, is omitted because it will not be emitted."
  (let ((table (make-hash-table :test #'equal))
        (seen (make-hash-table :test #'equal))
        (used (make-hash-table :test #'equal)))
    (dolist (node (etaf-web--find-all
                   main-node
                   (lambda (n) (memq (dom-tag n) '(h1 h2 h3 h4 h5 h6)))))
      (unless (eq node skip-heading)
        (let ((text (etaf-web--clean-text node)))
          (unless (string-empty-p text)
            (let* ((base (etaf-web--heading-slug text))
                   (count (1+ (or (gethash base seen) 0)))
                   (slug (if (= count 1) base (format "%s-%d" base count))))
              (while (gethash slug used)
                (setq count (1+ count)
                      slug (format "%s-%d" base count)))
              (puthash base count seen)
              (puthash slug t used)
              (when-let* ((id (etaf-web--attr node 'id))
                          ((not (string-empty-p id))))
                (puthash id slug table))
              (dolist (anchor (etaf-web--find-all
                               node (lambda (n) (eq (dom-tag n) 'a))))
                (when-let* ((aid (or (etaf-web--attr anchor 'id)
                                     (etaf-web--attr anchor 'name)))
                            ((not (string-empty-p aid))))
                  (puthash aid slug table))))))))
    table))

(provide 'etaf-web-compile-sanitize)
;;; etaf-web-compile-sanitize.el ends here
