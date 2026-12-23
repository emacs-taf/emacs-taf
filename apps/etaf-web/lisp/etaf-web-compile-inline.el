;;; etaf-web-compile-inline.el --- Compilation context, images & inline emission -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Compilation context, heading deduplication, image extraction/formatting,
;; math helpers, and inline Markdown emission for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'etaf-web-compile-sanitize)

;;; ---------------------------------------------------------------------------
;;; Compilation context & inline emission
;;; ---------------------------------------------------------------------------

(cl-defstruct (etaf-web--ctx (:constructor etaf-web--ctx-create))
  "Compilation state threaded through DOM emission."
  base-url
  image-rewriter
  doc-title        ; front-matter title for alt deduplication
  skip-heading     ; DOM node of leading h1 duplicating front matter title
  heading-ids      ; hash-table: html-id -> etaf-md heading slug
  parent-map       ; eq hash-table: DOM node -> parent DOM node
  page-lang-prior  ; optional weak page-level code language prior
  fn-defs          ; hash-table: id -> DOM node
  fn-order         ; list of referenced ids (reversed while collecting)
  fn-numbers       ; hash-table: id -> 1-based integer
  in-card          ; non-nil while emitting inside a `:::card' body
  in-heading       ; non-nil while emitting heading inline text
  emit-children-fn ; block-list emitter callback `(CHILDREN CTX) -> STRING'
  emit-block-fn)   ; single-block emitter callback `(NODE CTX) -> STRING'

(defun etaf-web--ctx-emit-children (children ctx)
  "Emit block CHILDREN under CTX via the registered children emitter."
  (funcall (etaf-web--ctx-emit-children-fn ctx) children ctx))

(defun etaf-web--ctx-emit-block (node ctx)
  "Emit single block NODE under CTX via the registered block emitter."
  (funcall (etaf-web--ctx-emit-block-fn ctx) node ctx))

(defun etaf-web--register-footnote (ctx id)
  "Return the 1-based footnote number for ID in CTX, or nil if undefined."
  (when (and id (gethash id (etaf-web--ctx-fn-defs ctx)))
    (or (gethash id (etaf-web--ctx-fn-numbers ctx))
        (let ((num (1+ (hash-table-count (etaf-web--ctx-fn-numbers ctx)))))
          (puthash id num (etaf-web--ctx-fn-numbers ctx))
          (push id (etaf-web--ctx-fn-order ctx))
          num))))

(defun etaf-web--inline-code (raw)
  "Wrap RAW string in a CommonMark code span using longest-backtick + 1."
  (let ((text (replace-regexp-in-string "\r?\n" " " (or raw "")))
        (max-run 0)
        (pos 0))
    (while (string-match "`+" text pos)
      (setq max-run (max max-run (- (match-end 0) (match-beginning 0)))
            pos (match-end 0)))
    (let* ((fence (make-string (1+ max-run) ?`))
           (needs-pad (and (not (string-empty-p text))
                           (or (eq (aref text 0) ?`)
                               (eq (aref text (1- (length text))) ?`)
                               (and (eq (aref text 0) ?\s)
                                    (eq (aref text (1- (length text))) ?\s)
                                    (not (string-blank-p text)))))))
      (if needs-pad
          (concat fence " " text " " fence)
        (concat fence text fence)))))

(defun etaf-web--wrap-inline (marker text)
  "Wrap TEXT with MARKER keeping leading/trailing spaces outside MARKER."
  (if (or (null text) (string-blank-p text))
      ""
    (let* ((lead (if (string-match "\\`[ \t]+" text) (match-string 0 text) ""))
           (trail (if (string-match "[ \t]+\\'" text) (match-string 0 text) ""))
           (core (string-trim text)))
      (if (string-empty-p core)
          ""
        (concat lead marker core marker trail)))))

(defun etaf-web--escape-link-label (text)
  "Escape raw square brackets in link/image alt label TEXT."
  (replace-regexp-in-string
   "\\([][]\\)" "\\\\\\1" (or text "")))

(defun etaf-web--format-link-dest (url)
  "Format URL for Markdown `(...)' destination."
  (if (string-match-p "[ \t()<>]" url)
      (format "<%s>" (replace-regexp-in-string "[<>]" "" url))
    url))

(defconst etaf-web--lazy-img-attrs
  '(data-src data-original data-lazy-src data-actualsrc data-original-src data-url)
  "Ordered lazy-load image attributes checked before `src'.")

(defun etaf-web--valid-img-url (raw)
  "Return trimmed RAW when it is a non-empty, non-`data:', safe image URL."
  (when (stringp raw)
    (let ((trimmed (string-trim raw)))
      (when (and (not (string-empty-p trimmed))
                 (not (string-prefix-p "data:" (downcase trimmed)))
                 (not (etaf-web--dangerous-url-p trimmed)))
        trimmed))))

(defun etaf-web--srcset-better-p (kind val best-url best-kind best-val)
  "Return non-nil when srcset candidate `(KIND VAL)' beats current best."
  (cond
   ((null best-url) t)
   ((and (eq kind 'w) (not (eq best-kind 'w))) t)
   ((and (eq kind best-kind) (> val best-val)) t)
   ((and (eq kind 'x) (null best-kind) (> val 0.0)) t)
   (t nil)))

(defun etaf-web--parse-srcset-descriptor (desc)
  "Parse srcset descriptor DESC into `(KIND . VAL)'."
  (cond
   ((string-match "\\`\\([0-9]+\\(?:\\.[0-9]+\\)?\\)[wW]\\'" desc)
    (cons 'w (string-to-number (match-string 1 desc))))
   ((string-match "\\`\\([0-9]+\\(?:\\.[0-9]+\\)?\\)[xX]\\'" desc)
    (cons 'x (string-to-number (match-string 1 desc))))
   (t (cons nil 0.0))))

(defun etaf-web--parse-srcset-best (srcset)
  "Return the highest-width/density URL candidate from HTML SRCSET, or nil.
Handles width descriptors such as `url 1200w' and density descriptors `2x'
while tolerating commas inside URL query parameters."
  (when (and (stringp srcset) (not (string-blank-p srcset)))
    (let ((pos 0)
          (len (length srcset))
          (best-url nil)
          (best-kind nil)
          (best-val -1.0))
      (while (< pos len)
        (while (and (< pos len) (memq (aref srcset pos) '(?\s ?\t ?\n ?\r ?,)))
          (setq pos (1+ pos)))
        (when (< pos len)
          (let ((start pos))
            (while (and (< pos len)
                        (not (memq (aref srcset pos) '(?\s ?\t ?\n ?\r))))
              (setq pos (1+ pos)))
            (let* ((token (substring srcset start pos))
                   (ends-comma (string-suffix-p "," token))
                   (url (if ends-comma (substring token 0 -1) token))
                   (parsed (cons nil 0.0)))
              (unless ends-comma
                (while (and (< pos len) (memq (aref srcset pos) '(?\s ?\t ?\n ?\r)))
                  (setq pos (1+ pos)))
                (let ((dstart pos))
                  (while (and (< pos len) (not (eq (aref srcset pos) ?,)))
                    (setq pos (1+ pos)))
                  (setq parsed (etaf-web--parse-srcset-descriptor
                                (string-trim (substring srcset dstart pos)))))
                (when (and (< pos len) (eq (aref srcset pos) ?,))
                  (setq pos (1+ pos))))
              (when (and (etaf-web--valid-img-url url)
                         (etaf-web--srcset-better-p
                          (car parsed) (cdr parsed) best-url best-kind best-val))
                (setq best-url url
                      best-kind (car parsed)
                      best-val (cdr parsed)))))))
      best-url)))

(defun etaf-web--img-raw-url (img-node)
  "Extract best raw image URL from `<img>' IMG-NODE using lazy-load priority."
  (when (etaf-web--node-p img-node)
    (or (cl-loop for attr in etaf-web--lazy-img-attrs
                 for val = (etaf-web--valid-img-url (etaf-web--attr img-node attr))
                 when val return val)
        (etaf-web--parse-srcset-best (etaf-web--attr img-node 'data-srcset))
        (etaf-web--parse-srcset-best (etaf-web--attr img-node 'srcset))
        (etaf-web--valid-img-url (etaf-web--attr img-node 'src)))))

(defun etaf-web--image-url-p (url)
  "Return non-nil when URL path points directly to a raster/vector image."
  (and (stringp url)
       (let ((case-fold-search t))
         (string-match-p
          "\\.\\(?:png\\|jpe?g\\|webp\\|gif\\|avif\\|bmp\\|svg\\)\\(?:[?#].*\\)?\\'"
          url))))

(defun etaf-web--lightbox-anchor-p (node ctx)
  "Return non-nil when `<a>' NODE wraps a sole image purely as a lightbox link."
  (when (and (etaf-web--node-p node) (eq (dom-tag node) 'a))
    (when-let* ((child (etaf-web--sole-media-child node)))
      (let* ((attrs (dom-attributes node))
             (tokens (etaf-web--class-tokens node))
             (href (etaf-web--resolve-url
                    (etaf-web--attr node 'href)
                    (etaf-web--ctx-base-url ctx)))
             (img-node (if (eq (dom-tag child) 'picture)
                           (etaf-web--find-first child (lambda (n) (eq (dom-tag n) 'img)))
                         child))
             (raw-img (and img-node (etaf-web--img-raw-url img-node))))
        (or (assq 'data-lightbox attrs)
            (assq 'data-fancybox attrs)
            (assq 'data-gallery attrs)
            (cl-some (lambda (tok)
                       (member tok '("lightbox" "fancybox" "glightbox"
                                     "photoswipe" "image-link" "img-link")))
                     tokens)
            (and href (etaf-web--image-url-p href))
            (and raw-img href
                 (equal href (etaf-web--resolve-url
                              raw-img (etaf-web--ctx-base-url ctx)))))))))

(defun etaf-web--clean-image-alt (alt ctx)
  "Return ALT cleaned for Markdown, dropping overlong or title-duplicate text."
  (let ((clean (string-trim (etaf-web--collapse-ws (or alt ""))))
        (doc-title (and ctx (etaf-web--ctx-doc-title ctx))))
    (cond
     ((string-empty-p clean) "")
     ((> (length clean) 60) "")
     ((and doc-title
           (member clean (etaf-web--title-candidates doc-title)))
      "")
     (t clean))))

(defun etaf-web--decodable-source-p (source-node url)
  "Return non-nil when `<source>' node SOURCE-NODE with URL is decodable."
  (let* ((mime (downcase (string-trim (or (etaf-web--attr source-node 'type) ""))))
         (clean-url (car (split-string (or url "") "[?#]")))
         (ext (downcase (or (file-name-extension clean-url) ""))))
    (cond
     ((not (string-empty-p mime))
      (member mime etaf-web--decodable-image-types))
     ((not (string-empty-p ext))
      (member ext etaf-web--decodable-image-exts))
     (t t))))

(defun etaf-web--parse-css-px (raw)
  "Return positive integer pixel value parsed from HTML/CSS RAW, or nil.
Accepts numeric values (`\"52\"', `\"52px\"', `\"52.5px\"'); rejects percentages
and relative units (`%`, `em`, `rem`, `auto')."
  (when (and (stringp raw)
             (string-match "\\`[ \t]*\\([0-9]+\\(?:\\.[0-9]+\\)?\\)\\(?:px\\)?[ \t]*\\'"
                           (downcase raw)))
    (let ((num (round (string-to-number (match-string 1 raw)))))
      (when (> num 0) num))))

(defun etaf-web--style-prop-px (style prop)
  "Return positive pixel number for CSS PROP in inline STYLE string, or nil."
  (when (and (stringp style) (not (string-blank-p style)))
    (let ((case-fold-search t))
      (when (string-match
             (format "\\(?:\\`\\|[; \t]\\)%s[ \t]*:[ \t]*\\([^;!]+\\)" prop)
             style)
        (etaf-web--parse-css-px (match-string 1 style))))))

(defun etaf-web--extract-img-dims (img-node)
  "Return `(WIDTH . HEIGHT)' CSS pixel bounds declared on IMG-NODE.
Reads HTML `width'/`height' attributes and inline CSS `width'/`height'/
`max-width'/`max-height'.  When only `max-*' bounds are declared, returns a
single-axis cap so downstream layout preserves natural aspect ratio."
  (when (etaf-web--node-p img-node)
    (let* ((style (etaf-web--attr img-node 'style))
           (aw (etaf-web--parse-css-px (etaf-web--attr img-node 'width)))
           (ah (etaf-web--parse-css-px (etaf-web--attr img-node 'height)))
           (sw (etaf-web--style-prop-px style "width"))
           (sh (etaf-web--style-prop-px style "height"))
           (mw (etaf-web--style-prop-px style "max-width"))
           (mh (etaf-web--style-prop-px style "max-height"))
           (w (or sw aw))
           (h (or sh ah)))
      (when (and w mw) (setq w (min w mw)))
      (when (and h mh) (setq h (min h mh)))
      (cond
       ((or w h) (cons w h))
       (mw (cons mw nil))
       (mh (cons nil mh))
       (t (cons nil nil))))))

(defun etaf-web--html-escape-attr (value)
  "Escape VALUE for a double-quoted HTML attribute."
  (let ((s (replace-regexp-in-string "&" "&amp;" (or value ""))))
    (setq s (replace-regexp-in-string "\"" "&quot;" s))
    (setq s (replace-regexp-in-string "<" "&lt;" s))
    (replace-regexp-in-string ">" "&gt;" s)))

(defun etaf-web--format-block-img (info &optional alt-override)
  "Format image INFO plist as Markdown or sized HTML `<img>' block.
Emits `<img src=... alt=... width=... height=...>' only when all declared CSS
pixel dimensions are bounded (<= 480 px), so compact icons, avatars and small
diagrams keep their declared size while wider figures emit Markdown and scale
proportionally to the reading column."
  (let* ((url (plist-get info :url))
         (alt (if alt-override alt-override (or (plist-get info :alt) "")))
         (w (plist-get info :width))
         (h (plist-get info :height)))
    (if (and (or w h)
             (or (null w) (<= w 480))
             (or (null h) (<= h 480)))
        (concat "<img src=\"" (etaf-web--html-escape-attr url) "\""
                " alt=\"" (etaf-web--html-escape-attr alt) "\""
                (when w (format " width=\"%d\"" w))
                (when h (format " height=\"%d\"" h))
                ">")
      (format "![%s](%s)"
              (etaf-web--escape-link-label alt)
              (etaf-web--format-link-dest url)))))

(defun etaf-web--extract-img-info (node ctx)
  "Return plist `(:url :alt :width :height)' for `<img>'/`<picture>', or nil.
Drops tracking pixels (declared <= 4 px in width or height)."
  (let* ((img (if (eq (dom-tag node) 'picture)
                  (etaf-web--find-first node (lambda (n) (eq (dom-tag n) 'img)))
                node))
         (dims (etaf-web--extract-img-dims img))
         (w (car dims))
         (h (cdr dims)))
    (unless (or (and w (<= w 4)) (and h (<= h 4)))
      (let* ((raw-url
              (if (eq (dom-tag node) 'picture)
                  (or (cl-loop for child in (dom-children node)
                               when (and (etaf-web--node-p child)
                                         (eq (dom-tag child) 'source))
                               for candidate =
                               (or (etaf-web--parse-srcset-best
                                    (etaf-web--attr child 'data-srcset))
                                   (etaf-web--parse-srcset-best
                                    (etaf-web--attr child 'srcset))
                                   (cl-loop for attr in etaf-web--lazy-img-attrs
                                            for v = (etaf-web--valid-img-url
                                                     (etaf-web--attr child attr))
                                            when v return v)
                                   (etaf-web--valid-img-url
                                    (etaf-web--attr child 'src)))
                               when (and candidate
                                         (etaf-web--decodable-source-p child candidate))
                               return candidate)
                      (etaf-web--img-raw-url img))
                (etaf-web--img-raw-url node)))
             (resolved (and raw-url
                            (etaf-web--resolve-url raw-url (etaf-web--ctx-base-url ctx))))
             (final-url (if (and resolved (etaf-web--ctx-image-rewriter ctx))
                            (or (funcall (etaf-web--ctx-image-rewriter ctx) resolved)
                                resolved)
                          resolved))
             (alt (etaf-web--clean-image-alt
                   (or (and img (etaf-web--attr img 'alt))
                       (and img (etaf-web--attr img 'title))
                       "")
                   ctx)))
        (when final-url
          (list :url final-url :alt alt :width w :height h))))))

(defun etaf-web--footnote-ref-id (node)
  "Return referenced footnote anchor id if NODE is a footnote ref, else nil."
  (when (etaf-web--node-p node)
    (let* ((link (cond
                  ((eq (dom-tag node) 'a) node)
                  ((eq (dom-tag node) 'sup)
                   (let ((significant
                          (cl-remove-if
                           (lambda (c) (and (stringp c) (string-blank-p c)))
                           (dom-children node))))
                     (when (and (= 1 (length significant))
                                (etaf-web--node-p (car significant))
                                (eq (dom-tag (car significant)) 'a))
                       (car significant))))
                  (t nil)))
           (href (and link (string-trim (or (etaf-web--attr link 'href) "")))))
      (when (and href (string-prefix-p "#" href) (> (length href) 1))
        (let ((id (substring href 1)))
          (when (or (eq (dom-tag node) 'sup)
                    (equal (downcase (or (etaf-web--attr link 'role) ""))
                           "doc-noteref")
                    (cl-some (lambda (c) (string-match-p "footnote" c))
                             (etaf-web--class-list link)))
            id))))))

(defconst etaf-web--attaching-punct-regexp
  "\\`\\(?:[，。；：、！？）】》]\\|[],.;:!?)]\\(?:\\'\\|[^a-zA-Z0-9]\\)\\)"
  "Punctuation prefix that must not take a synthetic preceding space.")

(defun etaf-web--implicit-inline-sep-p (prev-node prev-piece node piece)
  "Return non-nil when minified siblings PREV-NODE and NODE need a space.
Applies to directly adjacent hyperlinks (`<a><a>'), a hyperlink followed by a
separate subtitle/metadata/control element (`<a><small|time|cite|button|kbd>'),
any boundary involving a block element or `<button>'/`<kbd>' flattened into an
inline context (such as `<summary>'), or `<span>' siblings with distinct
non-empty CSS classes whose boundary is word-to-word."
  (when (and (etaf-web--node-p prev-node)
             (etaf-web--node-p node)
             (not (string-empty-p prev-piece))
             (not (string-empty-p piece))
             (not (string-match-p "[([“‘（【《]\\'" prev-piece))
             (not (string-match-p etaf-web--attaching-punct-regexp piece)))
    (let ((t1 (dom-tag prev-node))
          (t2 (dom-tag node)))
      (or (and (eq t1 'a) (memq t2 '(a small time cite button kbd)))
          (and (memq t1 '(a span)) (eq t2 'span)
               (string-match-p "\\]([^)\n]+)\\'" prev-piece)
               (string-match-p "\\`[A-Za-z0-9]" piece))
          (memq t1 '(button kbd))
          (memq t2 '(button kbd))
          (memq t1 etaf-web--block-tags)
          (memq t2 etaf-web--block-tags)
          (and (eq t1 'span) (eq t2 'span)
               (>= (length prev-piece) 2)
               (let ((c1 (etaf-web--class-list prev-node))
                     (c2 (etaf-web--class-list node)))
                 (and c1 c2 (not (equal c1 c2)))))))))

(defun etaf-web--cjk-char-p (ch)
  "Return non-nil when CH is a CJK ideograph."
  (and (stringp ch) (string-match-p "[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]" ch)))

(defun etaf-web--latin-char-p (ch)
  "Return non-nil when CH is a Latin letter or a digit."
  (and (stringp ch) (string-match-p "[A-Za-z0-9]" ch)))

(defun etaf-web--cjk-boundary-space-p (left right)
  "Return non-nil when LEFT and RIGHT meet as scripts that need a space.
A Chinese character next to a Latin letter or digit takes one separating
space, including when the two live in different inline elements."
  (let ((l (and (stringp left) (> (length left) 0) (substring left -1)))
        (r (and (stringp right) (> (length right) 0) (substring right 0 1))))
    (or (and (etaf-web--cjk-char-p l) (etaf-web--latin-char-p r))
        (and (etaf-web--latin-char-p l) (etaf-web--cjk-char-p r)))))

(defun etaf-web--unwrap-single-inline-media (node)
  "Unwrap up to two single-child inline wrappers around an `<img>'/`<picture>'."
  (let ((cur node)
        (steps 0))
    (while (and (< steps 2)
                (etaf-web--node-p cur)
                (memq (dom-tag cur) (if (= steps 0) '(span i em small) '(span i))))
      (let ((sig (etaf-web--significant-children cur)))
        (if (= (length sig) 1)
            (setq cur (car sig) steps (1+ steps))
          (setq cur nil steps 2))))
    (when (and (etaf-web--node-p cur) (memq (dom-tag cur) '(img picture)))
      cur)))

(defun etaf-web--inline-badge-img-alt (node ctx)
  "Return short alt text if NODE is an inline badge `<img>' wrapper, else nil."
  (when-let* ((media (etaf-web--unwrap-single-inline-media node))
              (info (etaf-web--extract-img-info media ctx))
              (alt (plist-get info :alt)))
    (when (and (not (string-empty-p alt)) (<= (length alt) 30))
      alt)))

(defun etaf-web--inline-needs-space-p (prev-node prev-piece node piece pending-space after-break)
  "Return non-nil when a space belongs between PREV-PIECE and PIECE."
  (when (not after-break)
    (let* ((implicit (and (not pending-space)
                          (etaf-web--implicit-inline-sep-p
                           prev-node prev-piece node piece)))
           (left-vis (if (and (etaf-web--node-p prev-node)
                              (not (memq (dom-tag prev-node) '(code kbd))))
                         (etaf-web--clean-text prev-node)
                       prev-piece))
           (right-vis (if (and (etaf-web--node-p node)
                               (not (memq (dom-tag node) '(code kbd))))
                          (etaf-web--clean-text node)
                        piece))
           (cjk (and (not pending-space)
                     (etaf-web--cjk-boundary-space-p left-vis right-vis))))
      (or (and pending-space
               (not (string-match-p etaf-web--attaching-punct-regexp piece)))
          implicit
          cjk))))

(defun etaf-web--consume-badge-run (first-alt rest ctx)
  "Consume consecutive inline badge images from REST after FIRST-ALT.
Return `(ALTS . REMAINING-NODES)'."
  (let ((alts (list first-alt))
        (scan rest)
        (consumed-rest rest))
    (while scan
      (let ((next (car scan)))
        (cond
         ((and (stringp next) (string-blank-p next))
          (setq scan (cdr scan)))
         ((etaf-web--inline-badge-img-alt next ctx)
          (push (etaf-web--inline-badge-img-alt next ctx) alts)
          (setq scan (cdr scan)
                consumed-rest scan))
         (t (setq scan nil)))))
    (cons (nreverse alts) consumed-rest)))

(defun etaf-web--emit-inlines (nodes ctx)
  "Compile list of inline DOM NODES under CTX into a Markdown inline string.
Preserves single spaces across inter-sibling source whitespace (including
newlines and tabs), avoids adding space before punctuation or inside code
spans, keeps `<br>' hard breaks intact, degrades runs of inline badge images
to ` · '-separated text, and separates minified adjacent links or spans."
  (let ((parts nil)
        (had-leading-ws nil)
        (pending-space nil)
        (after-break nil)
        (prev-node nil)
        (prev-piece nil)
        (rest nodes))
    (cl-labels
        ((mark-ws () (if parts (setq pending-space t) (setq had-leading-ws t)))
         (emit-piece (node piece lead-ws trail-ws)
           (when lead-ws (if parts (setq pending-space t) (setq had-leading-ws t)))
           (unless (string-empty-p piece)
             (when (and parts
                        (etaf-web--inline-needs-space-p
                         prev-node prev-piece node piece pending-space after-break))
               (push " " parts))
             (push piece parts)
             (setq prev-node node
                   prev-piece piece
                   after-break (string-suffix-p "\n" piece)
                   pending-space nil))
           (when trail-ws (if parts (setq pending-space t) (setq had-leading-ws t))))
         (emit-raw (node raw)
           (unless (string-empty-p raw)
             (emit-piece node
                         (string-trim raw "[ \t]+" "[ \t]+")
                         (string-match-p "\\`[ \t]" raw)
                         (string-match-p "[ \t]\\'" raw)))))
      (while rest
        (let ((node (pop rest)))
          (cond
           ((stringp node)
            (cond
             ((string-empty-p node) nil)
             ((string-blank-p node) (mark-ws))
             (t
              (let ((collapsed (etaf-web--collapse-ws node)))
                (emit-piece node
                            (string-trim collapsed " +" " +")
                            (string-prefix-p " " collapsed)
                            (string-suffix-p " " collapsed))))))
           ((not (etaf-web--node-p node)) nil)
           ((eq (dom-tag node) 'br)
            (if (etaf-web--ctx-in-heading ctx)
                (mark-ws)
              (setq pending-space nil)
              (cond
               ((and parts (equal (car parts) "\n\n")) nil)
               ((and parts (equal (car parts) "\\\n"))
                (setcar parts "\n\n")
                (setq prev-node node prev-piece "\n\n" after-break t))
               (t
                (push "\\\n" parts)
                (setq prev-node node prev-piece "\\\n" after-break t)))))
           ((eq (dom-tag node) 'code)
            (emit-piece node (etaf-web--inline-code (etaf-web--plain-text node)) nil nil))
           ((etaf-web--inline-badge-img-alt node ctx)
            (let* ((run (etaf-web--consume-badge-run
                         (etaf-web--inline-badge-img-alt node ctx) rest ctx))
                   (alts (car run)))
              (if (>= (length alts) 2)
                  (progn
                    (setq rest (cdr run))
                    (emit-piece node (mapconcat #'identity alts " · ") nil nil))
                (emit-raw node (etaf-web--emit-inline node ctx)))))
           (t (emit-raw node (etaf-web--emit-inline node ctx)))))))
    (let ((joined (mapconcat #'identity (nreverse parts) "")))
      (if (string-empty-p joined)
          (if (or had-leading-ws pending-space) " " "")
        (concat (if had-leading-ws " " "")
                (replace-regexp-in-string "[ \t]+\n" "\n" joined)
                (if (and pending-space (not after-break)) " " ""))))))

(defun etaf-web--strip-url-fragment (url)
  "Return URL without any `#fragment' and without a trailing slash."
  (when (stringp url)
    (let* ((no-frag (car (split-string url "#")))
           (trimmed (string-trim no-frag)))
      (if (and (> (length trimmed) 1)
               (string-suffix-p "/" trimmed)
               (not (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]+://\\'" trimmed)))
          (substring trimmed 0 -1)
        trimmed))))

(defun etaf-web--same-page-anchor-p (href base-url)
  "Return non-nil when HREF is a `#fragment' or same-page anchor of BASE-URL."
  (and (stringp href)
       (or (string-prefix-p "#" href)
           (and (string-match-p "#" href)
                (stringp base-url)
                (not (string-empty-p (string-trim base-url)))
                (equal (etaf-web--strip-url-fragment href)
                       (etaf-web--strip-url-fragment base-url))))))

(defun etaf-web--math-tex (math-node)
  "Extract raw LaTeX source from MathML `<math>' MATH-NODE, or nil.
Checks `<annotation encoding=\"application/x-tex\">' (and `TeX') before falling
back to the `alttext' attribute."
  (when (etaf-web--node-p math-node)
    (let* ((ann (etaf-web--find-first
                 math-node
                 (lambda (n)
                   (and (eq (dom-tag n) 'annotation)
                        (let ((enc (downcase (string-trim
                                              (or (etaf-web--attr n 'encoding) "")))))
                          (or (string-match-p "tex" enc)
                              (string-empty-p enc)))))))
           (raw (or (and ann (etaf-web--clean-text ann))
                    (let ((alt (etaf-web--attr math-node 'alttext)))
                      (and (stringp alt)
                           (string-trim (etaf-web--collapse-ws alt)))))))
      (when (and raw (not (string-empty-p raw)))
        raw))))

(defun etaf-web--block-math-p (node)
  "Return non-nil when DOM NODE is a display-mode `<math display=\"block\">'."
  (and (etaf-web--node-p node)
       (eq (dom-tag node) 'math)
       (equal (downcase (string-trim (or (etaf-web--attr node 'display) "")))
              "block")))

(defun etaf-web--math-fallback-text (node)
  "Extract readable plain text from MathML NODE skipping `<annotation>' nodes."
  (cond
   ((stringp node) node)
   ((not (etaf-web--node-p node)) "")
   ((memq (dom-tag node) '(annotation annotation-xml)) "")
   (t (mapconcat #'etaf-web--math-fallback-text (dom-children node) ""))))

(defun etaf-web--emit-math (node block-p)
  "Compile MathML `<math>' NODE into native `$...$' or `$$...$$' LaTeX."
  (let ((tex (etaf-web--math-tex node)))
    (cond
     ((and tex block-p)
      (format "$$\n%s\n$$" tex))
     (tex
      (format "$%s$" tex))
     (t
      (string-trim (etaf-web--collapse-ws (etaf-web--math-fallback-text node)))))))

(defun etaf-web--resolve-anchor-href (raw-href ctx)
  "Resolve RAW-HREF under CTX and remap same-page heading IDs to slugs."
  (let ((href (etaf-web--resolve-url raw-href (etaf-web--ctx-base-url ctx))))
    (if (and href (string-prefix-p "#" href))
        (if-let* ((mapped (and (etaf-web--ctx-heading-ids ctx)
                               (gethash (substring href 1)
                                        (etaf-web--ctx-heading-ids ctx)))))
            (concat "#" mapped)
          href)
      href)))

(defun etaf-web--emit-inline-anchor (node ctx)
  "Compile inline `<a>' NODE under CTX into Markdown text."
  (let* ((fn-id (etaf-web--footnote-ref-id node))
         (fn-num (and fn-id (etaf-web--register-footnote ctx fn-id))))
    (if fn-num
        (format "[^%d]" fn-num)
      (let* ((raw-href (etaf-web--attr node 'href))
             (href (etaf-web--resolve-anchor-href raw-href ctx))
             (sole-img (etaf-web--sole-media-child node)))
        (if (and sole-img (etaf-web--lightbox-anchor-p node ctx))
            (etaf-web--emit-inline sole-img ctx)
          (let* ((raw-body (etaf-web--emit-inlines (dom-children node) ctx))
                 (lead (if (string-match "\\`[ \t]+" raw-body)
                           (match-string 0 raw-body) ""))
                 (trail (if (string-match "[ \t]+\\'" raw-body)
                            (match-string 0 raw-body) ""))
                 (body (string-trim raw-body)))
            (cond
             ((and raw-href (etaf-web--dangerous-url-p raw-href)) "")
             ((null href) raw-body)
             ((and (etaf-web--ctx-in-heading ctx)
                   (etaf-web--same-page-anchor-p href (etaf-web--ctx-base-url ctx)))
              raw-body)
             ((string-empty-p body)
              (let ((title (string-trim (or (etaf-web--attr node 'title) ""))))
                (if (string-empty-p title)
                    ""
                  (concat lead
                          (format "[%s](%s)"
                                  (etaf-web--escape-link-label title)
                                  (etaf-web--format-link-dest href))
                          trail))))
             (t (concat lead
                        (format "[%s](%s)" body (etaf-web--format-link-dest href))
                        trail)))))))))

(defun etaf-web--emit-inline (node ctx)
  "Compile a single inline DOM NODE under CTX into Markdown text."
  (cond
   ((stringp node)
    (etaf-web--collapse-ws node))
   ((not (etaf-web--node-p node)) "")
   (t
    (pcase (dom-tag node)
      ('br (if (etaf-web--ctx-in-heading ctx) " " "\\\n"))
      ((or 'em 'i)
       (etaf-web--wrap-inline "*" (etaf-web--emit-inlines (dom-children node) ctx)))
      ((or 'strong 'b)
       (etaf-web--wrap-inline "**" (etaf-web--emit-inlines (dom-children node) ctx)))
      ((or 'del 's 'strike)
       (etaf-web--wrap-inline "~~" (etaf-web--emit-inlines (dom-children node) ctx)))
      ('mark
       (etaf-web--wrap-inline "==" (etaf-web--emit-inlines (dom-children node) ctx)))
      ('code
       (etaf-web--inline-code (etaf-web--plain-text node)))
      ('kbd
       (let ((label (etaf-web--clean-text node)))
         (cond
          ((string-empty-p label) "")
          ((string-match-p "[][]" label) (etaf-web--inline-code label))
          (t (format ":kbd[%s]"
                     (replace-regexp-in-string "[ \t]*\\+[ \t]*" "+" label))))))
      ('sub
       (etaf-web--wrap-inline "~" (etaf-web--emit-inlines (dom-children node) ctx)))
      ('sup
       (let* ((fn-id (etaf-web--footnote-ref-id node))
              (fn-num (and fn-id (etaf-web--register-footnote ctx fn-id))))
         (if fn-num
             (format "[^%d]" fn-num)
           (etaf-web--wrap-inline
            "^" (etaf-web--emit-inlines (dom-children node) ctx)))))
      ('a (etaf-web--emit-inline-anchor node ctx))
      ((or 'img 'picture)
       (if-let* ((info (etaf-web--extract-img-info node ctx)))
           (let ((alt (plist-get info :alt)))
             (if (string-empty-p alt)
                 ""
               (format "![%s](%s)"
                       (etaf-web--escape-link-label alt)
                       (etaf-web--format-link-dest (plist-get info :url)))))
         ""))
      ('math (etaf-web--emit-math node nil))
      ('input
       ;; Task checkboxes are consumed by `li'; ignore standalone inputs.
       "")
      (_ (etaf-web--emit-inlines (dom-children node) ctx))))))

(defun etaf-web--trim-block-inlines (text)
  "Trim outer whitespace and stray leading/trailing `<br>' breaks from TEXT."
  (let ((s (string-trim (or text ""))))
    (setq s (replace-regexp-in-string "\\`\\(?:\\\\[ \t\n]*\\)+" "" s))
    (setq s (replace-regexp-in-string "\\(?:[ \t\n]*\\\\\\)+\\'" "" s))
    (string-trim s)))


(provide 'etaf-web-compile-inline)
;;; etaf-web-compile-inline.el ends here
