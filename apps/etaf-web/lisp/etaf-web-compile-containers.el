;;; etaf-web-compile-containers.el --- Card-grid & tabs container emission -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Layout-aware container extraction and Markdown emission for card grids and
;; tabbed sections in `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'etaf-web-compile-sanitize)
(require 'etaf-web-compile-inline)

;;; ---------------------------------------------------------------------------
;;; Layout-aware containers: card grids, tabs, steps and timelines
;;; ---------------------------------------------------------------------------

(defun etaf-web--heading-link-href (node ctx)
  "Return resolved href when heading/title NODE is or wraps a primary link."
  (when (etaf-web--node-p node)
    (let ((link (if (eq (dom-tag node) 'a)
                    node
                  (etaf-web--find-first node (lambda (n) (eq (dom-tag n) 'a))))))
      (when link
        (let ((href (etaf-web--resolve-url
                     (etaf-web--attr link 'href)
                     (etaf-web--ctx-base-url ctx))))
          (when (and href (not (string-empty-p href)))
            href))))))

(defun etaf-web--strip-leading-separator (nodes)
  "Strip a leading punctuation separator (`:', `：', `-', `—') from NODES."
  (if (and nodes (stringp (car nodes)))
      (let ((rest (replace-regexp-in-string
                   "\\`[ \t\n\r]*[:：—–-][ \t\n\r]*" "" (car nodes))))
        (if (string-empty-p rest)
            (cdr nodes)
          (cons rest (cdr nodes))))
    nodes))

(defun etaf-web--strip-trailing-colon (text)
  "Trim whitespace and trailing colon from title TEXT."
  (string-trim
   (replace-regexp-in-string "[ \t]*[:：]+\\'" "" (or text ""))))

(defun etaf-web--extract-strong-title-from-p (p-node ctx)
  "If P-NODE starts with `<strong>' or `<b>', return `(TITLE HREF REST-P)'.
REST-P is nil when P-NODE held only the bold title, or a `<p>' node holding
the remaining inline children."
  (let* ((sig (etaf-web--significant-children p-node))
         (first (car sig)))
    (when (and first (etaf-web--node-p first))
      (let* ((is-bold (memq (dom-tag first) '(strong b)))
             (link-bold (and (eq (dom-tag first) 'a)
                             (let ((inner (etaf-web--significant-children first)))
                               (and (= (length inner) 1)
                                    (etaf-web--node-p (car inner))
                                    (memq (dom-tag (car inner)) '(strong b)))))))
        (when (or is-bold link-bold)
          (let ((title (etaf-web--strip-trailing-colon
                        (etaf-web--clean-text first)))
                (href (etaf-web--heading-link-href first ctx))
                (rem (etaf-web--strip-leading-separator (cdr sig))))
            (when (and (not (string-empty-p title)) (<= (length title) 80))
              (list title href
                    (when rem
                      (cons 'p (cons (dom-attributes p-node) rem)))))))))))

(defun etaf-web--extract-title-and-body (children ctx &optional allow-first-link)
  "Extract `(TITLE HREF BODY-NODES)' from CHILDREN under CTX, or nil.
Checks `h2'–`h4' headings, leading `strong'/`b' elements or bold-led `<p>',
and (when ALLOW-FIRST-LINK is non-nil) a leading `<a>' title link."
  (let ((sig (cl-remove-if (lambda (c) (and (stringp c) (string-blank-p c)))
                           children))
        (title nil)
        (href nil)
        (body nil))
    ;; 1. Direct h2..h4 heading (or wrapped in a single `<a>' or `<header>').
    (let ((head-idx
           (cl-position-if
            (lambda (c)
              (and (etaf-web--node-p c)
                   (or (memq (dom-tag c) '(h2 h3 h4))
                       (and (eq (dom-tag c) 'a)
                            (let ((in (etaf-web--significant-children c)))
                              (and (= (length in) 1)
                                   (etaf-web--node-p (car in))
                                   (memq (dom-tag (car in)) '(h2 h3 h4))))))))
            sig)))
      (when head-idx
        (let ((hnode (nth head-idx sig)))
          (setq title (etaf-web--clean-text hnode)
                href (etaf-web--heading-link-href hnode ctx)
                body (append (cl-subseq sig 0 head-idx)
                             (cl-subseq sig (1+ head-idx)))))))
    ;; 2. Heading nested inside a direct `<header>', `<div>' or `<section>' wrapper.
    (when (and (null title) sig)
      (let ((hdr-idx (cl-position-if
                      (lambda (c)
                        (and (etaf-web--node-p c)
                             (memq (dom-tag c) '(header div section))
                             (etaf-web--find-first
                              c (lambda (n) (memq (dom-tag n) '(h2 h3 h4))))))
                      sig)))
        (when hdr-idx
          (let* ((hdr (nth hdr-idx sig))
                 (inner (etaf-web--extract-title-and-body
                         (dom-children hdr) ctx nil)))
            (when inner
              (setq title (nth 0 inner)
                    href (nth 1 inner)
                    body (append (cl-subseq sig 0 hdr-idx)
                                 (nth 2 inner)
                                 (cl-subseq sig (1+ hdr-idx)))))))))
    ;; 3. Leading `<strong>' / `<b>' or `<p><strong>...</strong>...</p>'.
    (when (and (null title) sig (etaf-web--node-p (car sig)))
      (let ((first (car sig)))
        (cond
         ((or (memq (dom-tag first) '(strong b))
              (and (eq (dom-tag first) 'a)
                   (let ((in (etaf-web--significant-children first)))
                     (and (= (length in) 1)
                          (etaf-web--node-p (car in))
                          (memq (dom-tag (car in)) '(strong b))))))
          (let ((cand (etaf-web--strip-trailing-colon (etaf-web--clean-text first))))
            (when (and (not (string-empty-p cand)) (<= (length cand) 80))
              (setq title cand
                    href (etaf-web--heading-link-href first ctx)
                    body (etaf-web--strip-leading-separator (cdr sig))))))
         ((eq (dom-tag first) 'p)
          (when-let* ((res (etaf-web--extract-strong-title-from-p first ctx)))
            (setq title (nth 0 res)
                  href (nth 1 res)
                  body (if (nth 2 res)
                           (cons (nth 2 res) (cdr sig))
                         (cdr sig))))))))
    ;; 4. Leading `<a>' title link (e.g. `<figcaption><a href="...">name</a><span>desc</span></figcaption>').
    (when (and (null title) allow-first-link sig (etaf-web--node-p (car sig))
               (eq (dom-tag (car sig)) 'a)
               (not (etaf-web--sole-media-child (car sig))))
      (let ((cand (etaf-web--clean-text (car sig))))
        (when (and (not (string-empty-p cand)) (<= (length cand) 80))
          (setq title cand
                href (etaf-web--heading-link-href (car sig) ctx)
                body (cdr sig)))))
    (when (and title (not (string-empty-p (etaf-web--sanitize-attr-value title))))
      (list (etaf-web--sanitize-attr-value title) href body))))

(defun etaf-web--card-has-large-media-p (item)
  "Return non-nil when ITEM contains a non-icon image (unsized or > 120 px)."
  (cl-some (lambda (media)
             (let* ((img (if (eq (dom-tag media) 'picture)
                             (etaf-web--find-first
                              media (lambda (n) (eq (dom-tag n) 'img)))
                           media))
                    (dims (etaf-web--extract-img-dims img))
                    (w (car dims))
                    (h (cdr dims)))
               (or (and (null w) (null h))
                   (and w (> w 120))
                   (and h (> h 120)))))
           (etaf-web--find-all
            item (lambda (n) (memq (dom-tag n) '(img picture))))))

(defun etaf-web--card-disqualified-p (item)
  "Return non-nil when ITEM contains block structures unsuitable for a card."
  (or (not (etaf-web--node-p item))
      (etaf-web--find-first
       item (lambda (n)
              (or (memq (dom-tag n) '(pre table h1 details blockquote dl))
                  (and (memq (dom-tag n) '(ul ol))
                       (or (>= (length (etaf-web--find-all
                                        n (lambda (c) (eq (dom-tag c) 'li))))
                               4)
                           (> (length (etaf-web--clean-text n)) 120)))
                  (etaf-web--tablist-node-p n)
                  (etaf-web--steps-class-p n)
                  (etaf-web--timeline-class-p n))))))

(defun etaf-web--strip-card-leading-ordinal (body)
  "Drop a leading 1-3 digit decorative ordinal paragraph from card BODY."
  (if (not (stringp body))
      ""
    (let ((parts (split-string body "\n\n")))
      (if (and parts
               (string-match-p "\\`[0-9]\\{1,3\\}\\'"
                               (string-trim (car parts))))
          (mapconcat #'identity (cdr parts) "\n\n")
        body))))

(defun etaf-web--extract-figure-card (fig-node ctx)
  "Extract card plist `(:title T :href H :body B :plain-len N)' from FIG-NODE."
  (let* ((caption (cl-find-if (lambda (c)
                                (and (etaf-web--node-p c)
                                     (eq (dom-tag c) 'figcaption)))
                              (dom-children fig-node)))
         (media (etaf-web--find-first
                 fig-node (lambda (n) (memq (dom-tag n) '(picture img)))))
         (cap-res (and caption
                       (etaf-web--extract-title-and-body
                        (dom-children caption) ctx t))))
    (when cap-res
      (let* ((title (nth 0 cap-res))
             (href (nth 1 cap-res))
             (cap-rest (nth 2 cap-res))
             (plain-len (length (string-trim
                                 (etaf-web--collapse-ws
                                  (mapconcat #'etaf-web--plain-text cap-rest " ")))))
             (parts nil))
        (when media
          (when-let* ((info (etaf-web--extract-img-info media ctx)))
            (push (etaf-web--format-block-img info) parts)))
        (let ((cap-body (etaf-web--ctx-emit-children cap-rest ctx)))
          (unless (string-empty-p cap-body)
            (push cap-body parts)))
        (list :title title
              :href href
              :body (etaf-web--strip-card-leading-ordinal
                     (mapconcat #'identity (nreverse parts) "\n\n"))
              :plain-len plain-len)))))

(defun etaf-web--extract-nonfigure-card (item ctx strict-p)
  "Extract raw card plist from non-`<figure>' ITEM under CTX, or nil."
  (let* ((sig (etaf-web--significant-children item))
         (outer-link (cond
                      ((eq (dom-tag item) 'a) item)
                      ((and (= (length sig) 1)
                            (etaf-web--node-p (car sig))
                            (eq (dom-tag (car sig)) 'a))
                       (car sig))))
         (target (or outer-link item))
         (outer-href (and outer-link
                          (etaf-web--resolve-url
                           (etaf-web--attr outer-link 'href)
                           (etaf-web--ctx-base-url ctx))))
         (res (etaf-web--extract-title-and-body
               (dom-children target) ctx (not strict-p))))
    (when res
      (let* ((title (nth 0 res))
             (href (or (nth 1 res) outer-href))
             (body-nodes (nth 2 res))
             (plain-len (length (string-trim
                                 (etaf-web--collapse-ws
                                  (mapconcat #'etaf-web--plain-text body-nodes " ")))))
             (saved (etaf-web--ctx-in-card ctx))
             (body nil))
        (setf (etaf-web--ctx-in-card ctx) t)
        (unwind-protect
            (setq body (etaf-web--strip-card-leading-ordinal
                        (etaf-web--ctx-emit-children body-nodes ctx)))
          (setf (etaf-web--ctx-in-card ctx) saved))
        (list :title title :href href :body body :plain-len plain-len)))))

(defun etaf-web--extract-card (item ctx strict-p)
  "Extract card plist `(:title :href :body :plain-len)' from ITEM, or nil.
When STRICT-P is non-nil (class-less structural grid), applies tighter tag and
body-length bounds to avoid false positives on prose."
  (let ((allowed-tags (if strict-p
                          '(div article section figure a)
                        '(div article section figure a li))))
    (when (and (etaf-web--node-p item)
               (memq (dom-tag item) allowed-tags)
               (not (etaf-web--card-disqualified-p item)))
      (when-let* ((card (if (eq (dom-tag item) 'figure)
                            (etaf-web--extract-figure-card item ctx)
                          (etaf-web--extract-nonfigure-card item ctx strict-p))))
        (let ((title (plist-get card :title))
              (body (plist-get card :body))
              (plain-len (plist-get card :plain-len))
              (max-len (if strict-p 240 400))
              (large-media (etaf-web--card-has-large-media-p item))
              (p-count (length (etaf-web--find-all
                                item (lambda (n) (eq (dom-tag n) 'p))))))
          (when (and (not (string-empty-p title))
                     (<= (length title) (if strict-p 80 100))
                     (<= plain-len max-len)
                     (not (and large-media (or (> plain-len 120) (>= p-count 2))))
                     (if strict-p
                         (and (> plain-len 0) (not (string-empty-p body)))
                       (or (not (string-empty-p body))
                           (plist-get card :href))))
            card))))))

(defun etaf-web--row-wrapper-p (node)
  "Return non-nil when NODE is a `<div>' row wrapper inside a multi-row grid."
  (and (etaf-web--node-p node)
       (eq (dom-tag node) 'div)
       (or (etaf-web--grid-style-p node)
           (cl-some (lambda (tok)
                      (string-match-p
                       "\\(?:\\`\\|[-_]\\)\\(?:row\\|grid-row\\|card-row\\)\\'"
                       tok))
                    (etaf-web--class-tokens node)))))

(defun etaf-web--card-grid-items (node)
  "Return candidate card children of NODE, flattening uniform grid rows."
  (let ((elems (cl-remove-if
                (lambda (n)
                  (and (string-empty-p (etaf-web--clean-text n))
                       (not (etaf-web--find-first
                             n (lambda (c) (memq (dom-tag c) '(img picture)))))))
                (etaf-web--element-children node))))
    (if (and (>= (length elems) 2)
             (cl-every #'etaf-web--row-wrapper-p elems))
        (cl-loop for row in elems
                 append (etaf-web--element-children row))
      elems)))

(defun etaf-web--partition-cards (cards)
  "Split CARDS into `(COL-COUNT . CHUNK)' groups for `:::columns'.
2–3 cards stay in one group matching the count; 4 cards form one 2-column
2x2 grid; 5 or more cards split into 3-column batches (e.g. 5 -> 3+2)."
  (let ((n (length cards)))
    (cond
     ((<= n 3) (list (cons n cards)))
     ((= n 4) (list (cons 2 cards)))
     (t
      (let ((groups nil)
            (rest cards))
        (while rest
          (let ((chunk (seq-take rest 3)))
            (push (cons (length chunk) chunk) groups)
            (setq rest (nthcdr 3 rest))))
        (nreverse groups))))))

(defun etaf-web--format-card (card)
  "Format CARD plist as a `:::col' containing a `:::card' block."
  (let* ((title (plist-get card :title))
         (href (plist-get card :href))
         (body (or (plist-get card :body) ""))
         (attrs (concat (format "title=\"%s\"" title)
                        (when (and href (not (string-empty-p href)))
                          (format " href=\"%s\""
                                  (etaf-web--sanitize-attr-value href))))))
    (if (string-empty-p body)
        (format ":::col\n:::card {%s}\n:::\n:::" attrs)
      (format ":::col\n:::card {%s}\n%s\n:::\n:::" attrs body))))

(defun etaf-web--card-grid-coherent-p (elems cards)
  "Return non-nil when ELEMS and extracted CARDS form a coherent grid.
Requires homogeneous element tags and balanced card body lengths so
heterogeneous sections or lopsided prose blocks degrade cleanly into
sequential top-level blocks instead of tall bordered columns with blank voids."
  (and elems cards
       (let ((first-tag (dom-tag (car elems))))
         (cl-every (lambda (el) (eq (dom-tag el) first-tag)) elems))
       (let* ((lens (mapcar (lambda (c) (or (plist-get c :plain-len) 0)) cards))
              (max-len (apply #'max lens))
              (min-len (apply #'min lens)))
         (not (and (> max-len 140)
                   (or (= min-len 0)
                       (> max-len (* 4 min-len))))))))

(defun etaf-web--try-emit-card-grid (node ctx)
  "Compile card-grid DOM NODE into `:::columns' + `:::card' blocks, or nil."
  (when (and (not (etaf-web--ctx-in-card ctx))
             (etaf-web--node-p node)
             (memq (dom-tag node) '(div section ul ol))
             (not (etaf-web--steps-class-p node))
             (not (etaf-web--timeline-class-p node))
             (not (etaf-web--tabs-class-p node)))
    (let* ((has-loose-text
            (cl-some (lambda (c) (and (stringp c) (not (string-blank-p c))))
                     (dom-children node)))
           (class-grid (etaf-web--card-grid-class-p node))
           (elems (unless has-loose-text (etaf-web--card-grid-items node)))
           (row-flattened (and elems
                               (let ((direct (etaf-web--element-children node)))
                                 (and (>= (length direct) 2)
                                      (cl-every #'etaf-web--row-wrapper-p direct)))))
           (explicit (or class-grid row-flattened))
           (count (length elems)))
      (cond
       ;; Explicit class/CSS-grid container: >= 2 homogeneous, balanced cards.
       ((and explicit (>= count 2))
        (let ((cards (mapcar (lambda (el) (etaf-web--extract-card el ctx nil))
                             elems)))
          (when (and (cl-every #'identity cards)
                     (etaf-web--card-grid-coherent-p elems cards))
            (mapconcat
             (lambda (group)
               (format ":::columns {columns=\"%d\" min-width=\"22ch\" divider=false}\n%s\n:::"
                       (car group)
                       (mapconcat #'etaf-web--format-card (cdr group) "\n")))
             (etaf-web--partition-cards cards)
             "\n\n"))))
       ;; Structural homogeneity without grid class: div/section, 2..6 same-tag siblings.
       ((and (not explicit)
             (memq (dom-tag node) '(div section))
             (<= 2 count) (<= count 6)
             (not (cl-some (lambda (tok)
                             (string-match-p etaf-web--content-hint-regexp tok))
                           (etaf-web--class-tokens node)))
             (let ((first-tag (dom-tag (car elems))))
               (cl-every (lambda (el) (eq (dom-tag el) first-tag)) elems)))
        (let ((cards (mapcar (lambda (el) (etaf-web--extract-card el ctx t))
                             elems)))
          (when (and (cl-every #'identity cards)
                     (etaf-web--card-grid-coherent-p elems cards))
            (mapconcat
             (lambda (group)
               (format ":::columns {columns=\"%d\" min-width=\"22ch\" divider=false}\n%s\n:::"
                       (car group)
                       (mapconcat #'etaf-web--format-card (cdr group) "\n")))
             (etaf-web--partition-cards cards)
             "\n\n"))))))))

(defun etaf-web--tab-triggers (tablist-node)
  "Return ordered list of tab trigger DOM nodes inside TABLIST-NODE."
  (or (etaf-web--find-all
       tablist-node
       (lambda (n) (equal (downcase (string-trim (or (etaf-web--attr n 'role) "")))
                          "tab")))
      (etaf-web--find-all tablist-node (lambda (n) (eq (dom-tag n) 'button)))
      (etaf-web--find-all tablist-node (lambda (n) (eq (dom-tag n) 'a)))
      (etaf-web--find-all tablist-node (lambda (n) (eq (dom-tag n) 'li)))))

(defun etaf-web--tab-trigger-controls (trigger)
  "Return target panel id referenced by tab TRIGGER, or nil."
  (let ((ctrl (etaf-web--attr trigger 'aria-controls))
        (href (etaf-web--attr trigger 'href)))
    (cond
     ((and ctrl (not (string-blank-p ctrl))) (string-trim ctrl))
     ((and href (string-prefix-p "#" (string-trim href)))
      (substring (string-trim href) 1))
     (t nil))))

(defun etaf-web--tab-trigger-selected-p (trigger)
  "Return non-nil when tab TRIGGER is marked active/selected."
  (let ((aria (downcase (string-trim (or (etaf-web--attr trigger 'aria-selected) ""))))
        (classes (etaf-web--class-list trigger)))
    (or (equal aria "true")
        (cl-some (lambda (c) (member c '("active" "selected" "is-active")))
                 classes))))

(defun etaf-web--emit-tabs-from-parts (triggers panels ctx)
  "Compile paired tab TRIGGERS and PANELS under CTX into a `:::tabs' block."
  (when (and triggers panels)
    (let ((used (make-hash-table :test #'eq))
          (entries nil)
          (had-selected nil))
      (cl-loop
       for trigger in triggers
       for idx from 0
       for title = (etaf-web--sanitize-attr-value (etaf-web--clean-text trigger))
       when (not (string-empty-p title))
       do
       (let* ((ctrl (etaf-web--tab-trigger-controls trigger))
              (tid (etaf-web--attr trigger 'id))
              (panel
               (or (and ctrl
                        (cl-find-if
                         (lambda (p)
                           (and (not (gethash p used))
                                (equal (etaf-web--attr p 'id) ctrl)))
                         panels))
                   (and tid (not (string-empty-p tid))
                        (cl-find-if
                         (lambda (p)
                           (and (not (gethash p used))
                                (equal (etaf-web--attr p 'aria-labelledby) tid)))
                         panels))
                   (let ((pos-panel (nth idx panels)))
                     (and pos-panel (not (gethash pos-panel used)) pos-panel))
                   (cl-find-if (lambda (p) (not (gethash p used))) panels))))
         (when panel
           (puthash panel t used)
           (let* ((sel (and (not had-selected)
                            (etaf-web--tab-trigger-selected-p trigger)))
                  (body (etaf-web--ctx-emit-children (dom-children panel) ctx)))
             (when sel (setq had-selected t))
             (push (list :title title :selected sel :body body) entries)))))
      (setq entries (nreverse entries))
      (when entries
        (concat ":::tabs\n"
                (mapconcat
                 (lambda (entry)
                   (let ((hdr (if (plist-get entry :selected)
                                  (format "@tab {title=\"%s\" selected=true}"
                                          (plist-get entry :title))
                                (format "@tab {title=\"%s\"}"
                                        (plist-get entry :title))))
                         (body (plist-get entry :body)))
                     (if (string-empty-p body)
                         hdr
                       (concat hdr "\n" body))))
                 entries
                 "\n\n")
                "\n:::")))))

(defun etaf-web--panel-wrapper-children (node)
  "If NODE is a container holding only tabpanel elements, return them."
  (when (and (etaf-web--node-p node) (memq (dom-tag node) '(div section)))
    (let ((elems (etaf-web--element-children node)))
      (when (and elems (cl-every #'etaf-web--tabpanel-node-p elems))
        elems))))

(defun etaf-web--try-emit-tabs-container (node ctx)
  "Compile a `.tabs' / `.code-tabs' wrapper NODE into `:::tabs', or nil."
  (when (etaf-web--tabs-class-p node)
    (let* ((elems (etaf-web--element-children node))
           (tablist (cl-find-if #'etaf-web--tablist-node-p elems))
           (triggers (if tablist
                         (etaf-web--tab-triggers tablist)
                       (cl-remove-if-not
                        (lambda (e)
                          (or (eq (dom-tag e) 'button)
                              (equal (downcase (or (etaf-web--attr e 'role) ""))
                                     "tab")))
                        elems)))
           (panels (let ((direct (cl-remove-if-not #'etaf-web--tabpanel-node-p elems)))
                     (or direct
                         (cl-loop for e in elems
                                  unless (eq e tablist)
                                  for wrapped = (etaf-web--panel-wrapper-children e)
                                  when wrapped return wrapped)))))
      (when (and (>= (length triggers) 2) panels)
        (etaf-web--emit-tabs-from-parts triggers panels ctx)))))


(provide 'etaf-web-compile-containers)
;;; etaf-web-compile-containers.el ends here
