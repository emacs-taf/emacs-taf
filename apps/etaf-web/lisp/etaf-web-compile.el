;;; etaf-web-compile.el --- Pure HTML to etaf-md compiler -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Pure HTML -> `etaf-md' intermediate language compiler orchestrator.
;; Coordinates sanitization, readability extraction, inline/block/container/
;; stream emission, footnote assembly, and output normalization.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'etaf-web-lang)
(require 'etaf-web-compile-sanitize)
(require 'etaf-web-compile-readability)
(require 'etaf-web-compile-inline)
(require 'etaf-web-compile-blocks)
(require 'etaf-web-compile-containers)
(require 'etaf-web-compile-streams)

(defun etaf-web--consume-adjacent-tabpanels (nodes)
  "Consume leading tabpanels (or one tabpanel wrapper) from NODES.
Return `(PANELS . REMAINING-NODES)'."
  (let ((panels nil)
        (rest nodes))
    (while (and rest (stringp (car rest)) (string-blank-p (car rest)))
      (setq rest (cdr rest)))
    (cond
     ((and rest (etaf-web--tabpanel-node-p (car rest)))
      (let ((done nil))
        (while (and rest (not done))
          (cond
           ((and (stringp (car rest)) (string-blank-p (car rest)))
            (setq rest (cdr rest)))
           ((etaf-web--tabpanel-node-p (car rest))
            (push (pop rest) panels))
           (t (setq done t)))))
      (cons (nreverse panels) rest))
     ((and rest (etaf-web--panel-wrapper-children (car rest)))
      (cons (etaf-web--panel-wrapper-children (car rest)) (cdr rest)))
     (t (cons nil nodes)))))

(defun etaf-web--standalone-block-media (nodes ctx)
  "If NODES holds a single standalone image/lightbox wrapper, return it formatted."
  (let ((sig (cl-remove-if (lambda (c) (and (stringp c) (string-blank-p c)))
                           nodes)))
    (when (and (= (length sig) 1) (etaf-web--node-p (car sig)))
      (let* ((only (car sig))
             (media (cond
                     ((memq (dom-tag only) '(img picture)) only)
                     ((etaf-web--lightbox-anchor-p only ctx)
                      (etaf-web--sole-media-child only)))))
        (when media
          (if-let* ((info (etaf-web--extract-img-info media ctx)))
              (etaf-web--format-block-img info)
            ""))))))

(defun etaf-web--block-anchor-p (node)
  "Return non-nil when DOM NODE is an HTML5 block-level `<a>' container.
Under HTML5's transparent content model, an `<a>' wrapping block descendants
(`<div>', `<h3>', `<p>', `<figure>', `<section>', etc.) is a block-level linked
container rather than an inline text span."
  (and (etaf-web--node-p node)
       (eq (dom-tag node) 'a)
       (etaf-web--has-block-child-p node)))

(defun etaf-web--emit-block-anchor (node ctx)
  "Compile HTML5 block-level `<a>' NODE under CTX into structured Markdown blocks."
  (let* ((raw-href (etaf-web--attr node 'href))
         (href (etaf-web--resolve-url raw-href (etaf-web--ctx-base-url ctx)))
         (href (if (and href (string-prefix-p "#" href))
                   (if-let* ((mapped (and (etaf-web--ctx-heading-ids ctx)
                                          (gethash (substring href 1)
                                                   (etaf-web--ctx-heading-ids ctx)))))
                       (concat "#" mapped)
                     href)
                 href)))
    (cond
     ((and raw-href (etaf-web--dangerous-url-p raw-href)) "")
     ((etaf-web--lightbox-anchor-p node ctx)
      (when-let* ((media (etaf-web--sole-media-child node))
                  (info (etaf-web--extract-img-info media ctx)))
        (etaf-web--format-block-img info)))
     ((null href)
      (etaf-web--emit-children-blocks (dom-children node) ctx))
     (t
      (let* ((inner-children
              (let ((kids (dom-children node))
                    (depth 0))
                (while (< depth 3)
                  (let ((sig (etaf-web--significant-children
                              (cons 'div (cons nil kids)))))
                    (if (and (= (length sig) 1)
                             (etaf-web--node-p (car sig))
                             (memq (dom-tag (car sig)) '(article div section header)))
                        (setq kids (dom-children (car sig))
                              depth (1+ depth))
                      (setq depth 3))))
                kids))
             (heading-node (etaf-web--find-first
                            node (lambda (n) (memq (dom-tag n) '(h1 h2 h3 h4 h5 h6)))))
             (level (if heading-node
                        (max 2 (string-to-number
                                (substring (symbol-name (dom-tag heading-node)) 1)))
                      3))
             (extracted (etaf-web--extract-title-and-body inner-children ctx nil)))
        (if extracted
            (let* ((title (nth 0 extracted))
                   (target-href (or (nth 1 extracted) href))
                   (body-nodes (nth 2 extracted))
                   (head (format "%s [%s](%s)"
                                 (make-string level ?#)
                                 (etaf-web--escape-link-label title)
                                 (etaf-web--format-link-dest target-href)))
                   (body (etaf-web--emit-children-blocks body-nodes ctx)))
              (if (and body (not (string-empty-p body)))
                  (concat head "\n\n" body)
                head))
          (let ((body (etaf-web--emit-children-blocks (dom-children node) ctx)))
            (unless (string-empty-p body)
              (let* ((paras (split-string body "\n\n" t))
                     (first (car paras))
                     (rest (cdr paras)))
                (cond
                 ((and first
                       (not (string-match-p "\n" first))
                       (not (string-match-p "\\[.*\\](" first))
                       (string-match "\\`\\(#\\{1,6\\} \\)\\(.+\\)\\'" first))
                  (let ((hashes (match-string 1 first))
                        (htext (match-string 2 first)))
                    (mapconcat
                     #'identity
                     (cons (format "%s[%s](%s)"
                                   hashes
                                   (etaf-web--escape-link-label htext)
                                   (etaf-web--format-link-dest href))
                           rest)
                     "\n\n")))
                 ((and first
                       (<= (length first) 180)
                       (not (string-match-p "\n" first))
                       (not (string-match-p "^\\(?:#\\|!\\[\\|<img\\|:::\\|```\\|> \\|- \\)" first))
                       (not (string-match-p "\\[.*\\](" first)))
                  (mapconcat
                   #'identity
                   (cons (format "[%s](%s)"
                                 (etaf-web--escape-link-label first)
                                 (etaf-web--format-link-dest href))
                         rest)
                   "\n\n"))
                 ((and first (> (length first) 180)
                       (not (string-match-p "\\[.*\\](" body)))
                  (concat body "\n\n[查看详情](" (etaf-web--format-link-dest href) ")"))
                 (t body)))))))))))

(defun etaf-web--md-heading-level (block)
  "Return ATX heading level 1..6 when Markdown BLOCK is a single heading, or nil."
  (when (and (stringp block)
             (not (string-match-p "\n" block))
             (string-match "\\`\\(#\\{1,6\\}\\) " block))
    (length (match-string 1 block))))

(defun etaf-web--consume-short-meta-divs (first rest ctx)
  "Consume 2..6 consecutive short metadata divs starting at FIRST.
Return `(JOINED-LINE . REMAINING-NODES)' when >= 2 divs match, else nil."
  (let ((run (list first))
        (scan rest)
        (after-run rest))
    (while (and scan (< (length run) 6))
      (let ((next (car scan)))
        (cond
         ((and (stringp next) (string-blank-p next))
          (setq scan (cdr scan)))
         ((and (etaf-web--node-p next)
               (eq (dom-tag next) 'div)
               (etaf-web--short-meta-node-p next))
          (push next run)
          (setq scan (cdr scan) after-run scan))
         (t (setq scan nil)))))
    (when (>= (length run) 2)
      (let ((pieces (delq nil (mapcar (lambda (n)
                                        (etaf-web--render-single-line-inline n ctx))
                                      (nreverse run)))))
        (cons (and pieces (mapconcat #'identity pieces " · ")) after-run)))))

(defun etaf-web--emit-children-blocks (children ctx)
  "Compile mixed block/inline DOM CHILDREN under CTX into Markdown blocks."
  (let ((blocks nil)
        (inline-buf nil)
        (dropped-fn nil)
        (rest children))
    (cl-labels
        ((maybe-drop-fn-heading (next-block)
           (when dropped-fn
             (let ((prev-lvl (etaf-web--md-heading-level (car blocks)))
                   (next-lvl (and next-block (etaf-web--md-heading-level next-block))))
               (when (and prev-lvl (>= prev-lvl 2)
                          (or (null next-block)
                              (and next-lvl (<= next-lvl prev-lvl))))
                 (pop blocks)))
             (setq dropped-fn nil)))
         (push-block (blk)
           (when (and blk (not (string-empty-p blk)))
             (maybe-drop-fn-heading blk)
             (push blk blocks)))
         (flush-inlines ()
           (when inline-buf
             (let* ((items (nreverse inline-buf))
                    (solo (etaf-web--standalone-block-media items ctx))
                    (text (or solo
                              (etaf-web--trim-block-inlines
                               (etaf-web--emit-inlines items ctx)))))
               (push-block text))
             (setq inline-buf nil))))
      (while rest
        (let ((child (pop rest)))
          (cond
           ((and (etaf-web--node-p child)
                 (etaf-web--footnote-container-p child))
            (flush-inlines)
            (setq dropped-fn t))
           ((and (etaf-web--node-p child) (etaf-web--tablist-node-p child))
            (flush-inlines)
            (let* ((consumed (etaf-web--consume-adjacent-tabpanels rest))
                   (panels (car consumed))
                   (tabs-md (and panels
                                 (etaf-web--emit-tabs-from-parts
                                  (etaf-web--tab-triggers child) panels ctx))))
              (if tabs-md
                  (progn (push-block tabs-md) (setq rest (cdr consumed)))
                (push-block (etaf-web--emit-block child ctx)))))
           ((and (not (etaf-web--ctx-in-card ctx))
                 (etaf-web--node-p child)
                 (eq (dom-tag child) 'div)
                 (etaf-web--short-meta-node-p child))
            (flush-inlines)
            (if-let* ((meta-run (etaf-web--consume-short-meta-divs child rest ctx)))
                (progn
                  (setq rest (cdr meta-run))
                  (when (car meta-run) (push-block (car meta-run))))
              (push-block (etaf-web--emit-block child ctx))))
           ((and (etaf-web--node-p child)
                 (or (memq (dom-tag child) etaf-web--block-tags)
                     (etaf-web--has-block-child-p child)
                     (etaf-web--block-math-p child)
                     (etaf-web--callout-kind child)))
            (flush-inlines)
            (let ((blk (etaf-web--emit-block child ctx)))
              (if (and blk (not (string-empty-p blk)))
                  (push-block blk)
                (when (etaf-web--find-first child #'etaf-web--footnote-container-p)
                  (setq dropped-fn t)))))
           (t (push child inline-buf)))))
      (flush-inlines)
      (maybe-drop-fn-heading nil))
    (mapconcat #'identity (nreverse blocks) "\n\n")))

(defun etaf-web--emit-block (node ctx)
  "Compile a single block DOM NODE under CTX into Markdown text."
  (cond
   ((not (etaf-web--node-p node)) "")
   ((etaf-web--footnote-container-p node) "")
   ((etaf-web--callout-kind node)
    (etaf-web--emit-callout node (etaf-web--callout-kind node) ctx))
   (t
    (pcase (dom-tag node)
      ((and tag (guard (memq tag '(h1 h2 h3 h4 h5 h6))))
       (unless (eq node (etaf-web--ctx-skip-heading ctx))
         (let* ((level (string-to-number (substring (symbol-name tag) 1)))
                (text (etaf-web--emit-heading-text (dom-children node) ctx)))
           (unless (string-empty-p text)
             (concat (make-string level ?#) " " text)))))
      ('p
       (let* ((solo (etaf-web--standalone-block-media (dom-children node) ctx))
              (text (or solo
                        (etaf-web--trim-block-inlines
                         (etaf-web--emit-inlines (dom-children node) ctx)))))
         (unless (string-empty-p text) text)))
      ('pre (etaf-web--emit-code-block node ctx))
      ('table (etaf-web--emit-table node ctx))
      ((or 'ul 'ol)
       (or (etaf-web--try-emit-steps node ctx)
           (etaf-web--try-emit-timeline node ctx)
           (etaf-web--try-emit-card-grid node ctx)
           (etaf-web--try-emit-entry-stream node ctx)
           (etaf-web--try-emit-meta-list node ctx)
           (etaf-web--emit-list node 0 ctx)))
      ('dl (etaf-web--emit-dl node ctx))
      ('blockquote (etaf-web--emit-blockquote node ctx))
      ('hr "---")
      ('details (etaf-web--emit-details node ctx))
      ('figure (etaf-web--emit-figure node ctx))
      ('math (etaf-web--emit-math node (etaf-web--block-math-p node)))
      ('a (if (etaf-web--block-anchor-p node)
              (etaf-web--emit-block-anchor node ctx)
            (etaf-web--emit-inline node ctx)))
      ((or 'div 'section)
       (or (etaf-web--try-emit-tabs-container node ctx)
           (etaf-web--try-emit-steps node ctx)
           (etaf-web--try-emit-timeline node ctx)
           (etaf-web--try-emit-card-grid node ctx)
           (etaf-web--try-emit-entry-stream node ctx)
           (etaf-web--emit-children-blocks (dom-children node) ctx)))
      ((or 'article 'main 'header 'body 'html 'hgroup 'address 'fieldset)
       (etaf-web--emit-children-blocks (dom-children node) ctx))
      (_ (etaf-web--emit-children-blocks (dom-children node) ctx))))))

(defun etaf-web--emit-footnotes (ctx)
  "Emit referenced GFM footnote definitions accumulated in CTX, or nil."
  (let ((ordered (nreverse (copy-sequence (etaf-web--ctx-fn-order ctx))))
        (entries nil))
    (dolist (id ordered)
      (when-let* ((def-node (gethash id (etaf-web--ctx-fn-defs ctx)))
                  (num (gethash id (etaf-web--ctx-fn-numbers ctx))))
        (let ((body (etaf-web--emit-children-blocks (dom-children def-node) ctx)))
          (unless (string-empty-p body)
            (let ((lines (split-string body "\n")))
              (push (mapconcat
                     #'identity
                     (cons (format "[^%d]: %s" num (car lines))
                           (mapcar (lambda (l)
                                     (if (string-empty-p l) "" (concat "    " l)))
                                   (cdr lines)))
                     "\n")
                    entries))))))
    (when entries
      (mapconcat #'identity (nreverse entries) "\n\n"))))

;;; ---------------------------------------------------------------------------
;;; Output normalization & entry points
;;; ---------------------------------------------------------------------------

(defun etaf-web--normalize-markdown (text)
  "Trim trailing spaces, collapse blank lines and ensure one trailing newline."
  (let* ((unix (replace-regexp-in-string "\r\n?" "\n" (or text "")))
         (no-trail (replace-regexp-in-string "[ \t]+$" "" unix))
         (collapsed (replace-regexp-in-string "\n\\{3,\\}" "\n\n" no-trail))
         (trimmed (string-trim collapsed "\n+" "\n+")))
    (if (string-empty-p trimmed)
        "\n"
      (concat trimmed "\n"))))

(defun etaf-web--prose-text (markdown)
  "Return MARKDOWN's readable prose, without syntax, targets or front matter."
  (let* ((text (or markdown ""))
         (split (etaf-doc-frontmatter-split text))
         (body (if split (plist-get split :body) text))
         (plain (replace-regexp-in-string "\\]([^)]*)" "]" body))
         (plain (replace-regexp-in-string "<[^>]*>" " " plain))
         (plain (replace-regexp-in-string "\\(?:https?\\|browser\\):[^[:space:]]+" " " plain)))
    (string-trim (replace-regexp-in-string "[`*_#>|:~\\[\\]()!-]" " " plain))))

(defun etaf-web--markdown-thin-p (markdown)
  "Return non-nil when MARKDOWN carries no sentence of its own.
A page shell keeps its navigation words but no prose, so a long line is the
signal that a page has something to read.  Link targets, image URLs and front
matter do not count."
  (let* ((prose (etaf-web--prose-text markdown))
         (chars (length (replace-regexp-in-string "[ \t\n]+" " " prose)))
         (longest (apply #'max 0
                         (mapcar (lambda (line) (length (string-trim line)))
                                 (split-string prose "\n")))))
    (or (etaf-web--noscript-warning-p prose)
        (and (< longest 40) (< chars 400)))))

(defun etaf-web--noscript-warning-p (text)
  "Return non-nil when TEXT looks like a JavaScript-required stub notice."
  (let ((norm (downcase (string-trim (replace-regexp-in-string "[ \t\n]+" " " (or text ""))))))
    (and (< (length norm) 240)
         (or (string-match-p
              (concat "enable javascript\\|javascript is required\\|requires? javascript\\|"
                      "turn on javascript\\|without javascript\\|javascript disabled\\|"
                      "javascript enabled\\|work with javascript\\|javascript to run\\|"
                      "javascript to view\\|browser does not support javascript")
              norm)
             (string-match-p
              (concat "开启\\s-*javascript\\|启用\\s-*javascript\\|需要\\s-*javascript\\|"
                      "不支持\\s-*javascript\\|开启脚本\\|启用脚本\\|正在进行安全检测\\|"
                      "请完成安全验证\\|人机验证")
              norm)))))

(defun etaf-web--compile-extracted (main fn-roots meta base-url image-rewriter)
  "Emit normalized Markdown from extracted MAIN, FN-ROOTS and META."
  (let* ((title (cdr (assoc "title" meta)))
         (skip-heading (etaf-web--leading-duplicate-h1 main title))
         (fn-defs (etaf-web--collect-footnote-defs main fn-roots))
         (heading-ids (etaf-web--collect-heading-ids main skip-heading))
         (parent-map (etaf-web-lang--build-parent-map main))
         (page-lang-prior (etaf-web-lang--page-prior main parent-map base-url title))
         (ctx (etaf-web--ctx-create
               :base-url base-url
               :image-rewriter image-rewriter
               :doc-title title
               :skip-heading skip-heading
               :heading-ids heading-ids
               :parent-map parent-map
               :page-lang-prior page-lang-prior
               :fn-defs fn-defs
               :fn-order nil
               :fn-numbers (make-hash-table :test #'equal)
               :emit-children-fn #'etaf-web--emit-children-blocks
               :emit-block-fn #'etaf-web--emit-block))
         (front (etaf-web--format-front-matter meta))
         (body (etaf-web--emit-block main ctx))
         (footnotes (etaf-web--emit-footnotes ctx))
         (sections (delq nil
                         (mapcar (lambda (s)
                                   (and (stringp s) (not (string-empty-p s)) s))
                                 (list front body footnotes)))))
    (etaf-web--normalize-markdown
     (mapconcat #'identity sections "\n\n"))))

(defun etaf-web--compile-noscript-fallback (parsed meta base-url image-rewriter primary-prose-len)
  "Compile substantive `<noscript>' SSR fallback from PARSED DOM, or nil.
Runs only when the primary sanitized body yielded thin prose compared to
PRIMARY-PROSE-LEN.  Nodes inside `<noscript>' are strictly sanitized through
`etaf-web--sanitize-dom', and JavaScript-required notices are rejected."
  (let* ((ns-nodes (etaf-web--find-all parsed (lambda (n) (eq (dom-tag n) 'noscript))))
         (children (cl-loop for n in ns-nodes append (dom-children n)))
         (sanitized (delq nil (mapcar #'etaf-web--sanitize-dom children))))
    (when sanitized
      (let* ((synthetic-body (cons 'body (cons nil sanitized)))
             (extracted (etaf-web--extract-main synthetic-body))
             (ns-main (car extracted))
             (ns-fns (cdr extracted))
             (ns-md (etaf-web--compile-extracted
                     ns-main ns-fns meta base-url image-rewriter))
             (ns-prose (etaf-web--prose-text ns-md))
             (ns-len (length (replace-regexp-in-string "[ \t\n]+" " " ns-prose))))
        (when (and (> ns-len 0)
                   (not (etaf-web--noscript-warning-p ns-prose))
                   (or (not (etaf-web--markdown-thin-p ns-md))
                       (and (>= ns-len 120)
                            (>= ns-len (* 2 (max 1 primary-prose-len))))))
          ns-md)))))

(defun etaf-web--clean-fragment-node (node in-onebox)
  "Recursively clean fragment DOM NODE with IN-ONEBOX state."
  (cond
   ((stringp node) node)
   ((not (etaf-web--node-p node)) nil)
   (t
    (let* ((tag (dom-tag node))
           (attrs (dom-attributes node))
           (tokens (etaf-web--class-tokens node))
           (hidden (or (assq 'hidden attrs)
                       (equal (downcase (or (etaf-web--attr node 'aria-hidden) ""))
                              "true")
                       (etaf-web--inline-hidden-p node))))
      (cond
       (hidden nil)
       ((and (eq tag 'div)
             (or (member "meta" tokens) (member "onebox-metadata" tokens)))
        nil)
       ((and (eq tag 'img)
             (or (member "site-icon" tokens)
                 (and in-onebox
                      (or (member "thumbnail" tokens)
                          (member "onebox-avatar" tokens)
                          (member "avatar" tokens)))))
        nil)
       ((and (eq tag 'img) (member "emoji" tokens))
        (let ((alt (string-trim (or (etaf-web--attr node 'alt)
                                    (etaf-web--attr node 'title) ""))))
          (unless (string-empty-p alt) alt)))
       ((and (eq tag 'aside) (member "onebox" tokens))
        (when-let* ((kids (delq nil (mapcar (lambda (c) (etaf-web--clean-fragment-node c t))
                                            (dom-children node)))))
          (cons 'blockquote (cons nil kids))))
       ((and (eq tag 'aside) (member "quote" tokens))
        (when-let* ((kids (delq nil (mapcar (lambda (c) (etaf-web--clean-fragment-node c nil))
                                            (dom-children node)))))
          (if (cl-some (lambda (k) (and (etaf-web--node-p k) (eq (dom-tag k) 'blockquote)))
                       kids)
              (cons 'div (cons nil kids))
            (cons 'blockquote (cons nil kids)))))
       ((and in-onebox (eq tag 'header) (member "source" tokens)) nil)
       (t
        (let ((kids (delq nil (mapcar (lambda (c) (etaf-web--clean-fragment-node c in-onebox))
                                      (dom-children node)))))
          (cons tag (cons attrs kids)))))))))

(defun etaf-web--prepare-fragment (dom)
  "Prepare isolated content fragment DOM without full-page main extraction.
Preserves all body blocks, turns `<aside class=\"quote\">' and
`<aside class=\"onebox\">' into clean `<blockquote>' blocks, removes hidden
nodes and lightbox/onebox utility chrome, and replaces inline `<img
class=\"emoji\">' icons with their text label."
  (let ((body (or (etaf-web--find-first dom (lambda (n) (eq (dom-tag n) 'body)))
                  dom)))
    (etaf-web--clean-fragment-node body nil)))

(cl-defun etaf-web--compile (html &key base-url image-rewriter fragment)
  "Compile HTML into a plist `(:markdown STRING :meta ALIST :title STRING)'.
BASE-URL resolves relative links and images.  IMAGE-REWRITER, when non-nil, is
called with each resolved image URL and returns a replacement URL or path.
When FRAGMENT is non-nil, treats HTML as an already-isolated body fragment
(such as a forum post) and skips page-level main-content extraction and
`<aside>' boilerplate deletion."
  (let* ((parsed (etaf-web--parse-html html))
         (clean (etaf-web--sanitize-dom parsed))
         (extracted (if fragment
                        (cons (etaf-web--prepare-fragment clean) nil)
                      (etaf-web--extract-main clean)))
         (main (car extracted))
         (fn-roots (cdr extracted))
         (meta (if fragment nil (etaf-web--extract-meta clean main base-url)))
         (markdown (etaf-web--compile-extracted
                    main fn-roots meta base-url image-rewriter))
         (noscript-used nil))
    (when (and (not fragment) (etaf-web--markdown-thin-p markdown))
      (let* ((primary-len (length (replace-regexp-in-string
                                   "[ \t\n]+" " "
                                   (etaf-web--prose-text markdown))))
             (fallback (etaf-web--compile-noscript-fallback
                        parsed meta base-url image-rewriter primary-len)))
        (when fallback
          (setq markdown fallback
                noscript-used t))))
    (list :markdown markdown
          :meta meta
          :title (cdr (assoc "title" meta))
          :noscript-used noscript-used)))

(cl-defun etaf-web-to-markdown (html &key base-url)
  "Compile HTML string into `etaf-md' intermediate language text.
Pure function with no network or disk I/O.  BASE-URL, when given, resolves
relative links and image sources into absolute URLs while preserving `#anchor'
fragments.  Signals `etaf-web-error' on invalid input or missing libxml."
  (plist-get (etaf-web--compile html :base-url base-url) :markdown))

(provide 'etaf-web-compile)
;;; etaf-web-compile.el ends here
