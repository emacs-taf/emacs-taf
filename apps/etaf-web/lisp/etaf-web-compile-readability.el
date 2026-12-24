;;; etaf-web-compile-readability.el --- Boilerplate pruning & main-content extraction -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Boilerplate pruning, main-content density extraction, and footnote
;; collection for the `etaf-web' HTML compiler.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'etaf-web-compile-sanitize)

;;; ---------------------------------------------------------------------------
;;; Boilerplate pruning & main-content extraction
;;; ---------------------------------------------------------------------------

(defun etaf-web--contains-landmark-p (node)
  "Return non-nil when NODE contains an `<article>' or `<main>' descendant."
  (and (etaf-web--node-p node)
       (cl-some (lambda (child)
                  (and (etaf-web--node-p child)
                       (or (memq (dom-tag child) '(article main))
                           (equal (downcase (or (etaf-web--attr child 'role) ""))
                                  "main")
                           (etaf-web--contains-landmark-p child))))
                (dom-children node))))

(defun etaf-web--non-link-text (node)
  "Return plain text inside DOM NODE excluding text inside `<a>' elements."
  (cond
   ((stringp node) node)
   ((not (etaf-web--node-p node)) "")
   ((eq (dom-tag node) 'a) "")
   (t (mapconcat #'etaf-web--non-link-text (dom-children node) ""))))

(defun etaf-web--bracket-nav-line-p (node)
  "Return non-nil when NODE is a line of bracketed nav links like `[Contents]'."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(p div span))
             (not (etaf-web--has-block-child-p node)))
    (let* ((text (etaf-web--clean-text node))
           (links (etaf-web--find-all node (lambda (n) (eq (dom-tag n) 'a))))
           (non-link (string-trim (etaf-web--collapse-ws
                                   (etaf-web--non-link-text node)))))
      (and (>= (length links) 1)
           (<= (length text) 160)
           (string-match-p
            "\\`\\(?:\\[[[:alnum:] _-]+\\][ \t|·/,-]*\\)+\\'"
            text)
           (string-match-p "\\`[][ \t|·/,-]*\\'" non-link)))))

(defun etaf-web--makeinfo-nav-block-p (node)
  "Return non-nil when DOM NODE is a makeinfo/texinfo navigation paragraph."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(p div span))
             (not (etaf-web--has-block-child-p node)))
    (let ((text (etaf-web--clean-text node))
          (case-fold-search nil))
      (and (<= (length text) 400)
           (or (and (string-match-p "\\`\\(?:Next\\|Previous\\|Up\\):[ \t]" text)
                    (etaf-web--find-first node (lambda (n) (eq (dom-tag n) 'a)))
                    (or (string-match-p "\\b\\(?:Next\\|Previous\\|Up\\):[ \t]"
                                        text 1)
                        (string-match-p "\\[\\(?:Contents\\|Index\\|Top\\)\\]"
                                        text)
                        (etaf-web--find-first
                         node
                         (lambda (n)
                           (and (eq (dom-tag n) 'a)
                                (member (downcase (or (etaf-web--attr n 'rel) ""))
                                        '("next" "prev" "previous" "up"
                                          "contents" "index")))))))
               (etaf-web--bracket-nav-line-p node))))))

(defun etaf-web--breadcrumb-block-p (node)
  "Return non-nil when DOM NODE is a short breadcrumb trail of links."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(p div))
             (not (etaf-web--has-block-child-p node)))
    (let* ((links (etaf-web--find-all node (lambda (n) (eq (dom-tag n) 'a))))
           (text (etaf-web--clean-text node))
           (non-link (string-trim (etaf-web--collapse-ws
                                   (etaf-web--non-link-text node)))))
      (and (> (length links) 2)
           (<= (length text) 160)
           (not (string-empty-p non-link))
           (or (and (string-match-p "\\`[ \t>/›»·|]+\\'" non-link)
                    (string-match-p "[>/›»]" non-link))
               (and (string-match "\\`\\([ \t>/›»·|]+\\)\\([^>/›»]+\\)\\'"
                                  non-link)
                    (let ((sep (match-string 1 non-link))
                          (tail (match-string 2 non-link)))
                      (and (>= (length (replace-regexp-in-string "[^>/›»]" "" sep))
                               2)
                           (<= (length (string-trim tail)) 40)))))))))

(defun etaf-web--decorative-anchor-block-p (node)
  "Return non-nil when NODE is a short block of only in-page `#anchor' link(s)."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(p div))
             (not (etaf-web--has-block-child-p node)))
    (let* ((links (etaf-web--find-all node (lambda (n) (eq (dom-tag n) 'a))))
           (text (etaf-web--clean-text node))
           (non-link (string-trim (etaf-web--collapse-ws
                                   (etaf-web--non-link-text node)))))
      (and links
           (not (string-empty-p text))
           (<= (length text) 10)
           (cl-every (lambda (a)
                       (let ((href (string-trim (or (etaf-web--attr a 'href) ""))))
                         (string-prefix-p "#" href)))
                     links)
           (not (string-match-p "[[:alnum:]\u4e00-\u9fff]" non-link))))))

(defconst etaf-web--noise-container-substr-regexp
  (concat
   "breadcrumb\\|crumbs?\\|share\\(?:[^a-z]\\|\\'\\)\\|sharing\\|social\\|related\\|recommend\\|"
   "statement\\|disclaimer\\|app-download\\|download-app\\|down[-_]app\\|"
   "comment\\|ad-tips\\|ad-box\\|ad-wrap")
  "Class or id substrings identifying non-article chrome containers.")

(defconst etaf-web--noise-tag-token-regexp
  "\\(?:\\`\\|[-_]\\)\\(?:tags?\\|keywords?\\)\\(?:\\'\\|[-_]\\)"
  "Class or id word-bounded pattern for tag/keyword containers.")

(defconst etaf-web--noise-section-heading-regexp
  (concat
   "\\`\\(?:"
   "相关文章\\|相关阅读\\|相关推荐\\|延伸阅读\\|推荐阅读\\|精彩推荐\\|"
   "猜你喜欢\\|你可能还喜欢\\|热门推荐\\|热点推荐\\|"
   "关键词\\|标签\\|文章标签\\|"
   "分享\\|分享到\\|分享本文\\|"
   "声明\\|广告声明\\|免责声明\\|版权声明\\|"
   "related articles?\\|related posts?\\|related reading\\|"
   "recommended\\|recommended reading\\|you may also like\\|"
   "tags?\\|keywords?\\|share\\|share this\\|disclaimer"
   "\\)[：:]*\\'")
  "Heading titles whose entire section is dropped as site noise.")

(defun etaf-web--noise-heading-level (node)
  "Return heading level (2..4) when NODE is a noise-section heading, else nil."
  (when (and (etaf-web--node-p node) (memq (dom-tag node) '(h2 h3 h4)))
    (let ((text (downcase (etaf-web--clean-text node))))
      (when (string-match-p etaf-web--noise-section-heading-regexp text)
        (string-to-number (substring (symbol-name (dom-tag node)) 1))))))

(defun etaf-web--heading-level (node)
  "Return heading level (1..6) for DOM NODE, or nil."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(h1 h2 h3 h4 h5 h6)))
    (string-to-number (substring (symbol-name (dom-tag node)) 1))))

(defun etaf-web--noise-section-container-p (node)
  "Return non-nil when section/div NODE opens directly with a noise heading."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(section div)))
    (let ((first (etaf-web--first-content-block node)))
      (and first (etaf-web--noise-heading-level first) t))))

(defun etaf-web--button-only-block-p (node)
  "Return non-nil when block NODE contains only `<button>' UI controls."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div p)))
    (let ((significant (cl-remove-if
                        (lambda (c) (and (stringp c) (string-blank-p c)))
                        (dom-children node))))
      (and significant
           (cl-every (lambda (c)
                       (and (etaf-web--node-p c) (eq (dom-tag c) 'button)))
                     significant)))))

(defun etaf-web--action-noise-block-p (node)
  "Return non-nil when leaf block NODE is a disclaimer or pure action prompt."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(p div a))
             (not (etaf-web--has-block-child-p node)))
    (let ((text (etaf-web--clean-text node))
          (case-fold-search t))
      (cond
       ((string-empty-p text) nil)
       ;; Legal / ad disclaimer boilerplate paragraph.
       ((and (<= (length text) 220)
             (string-match-p "\\`\\(?:广告声明\\|免责声明\\|版权声明\\)[：:]" text))
        t)
       ;; Short keyword/tag metadata strip (e.g. `关键词：Steam').
       ((and (<= (length text) 80)
             (string-match-p "\\`\\(?:关键词\\|标签\\|tags?\\|keywords?\\)[：:]" text)
             (or (etaf-web--find-first node (lambda (n) (eq (dom-tag n) 'a)))
                 (and (<= (length text) 40)
                      (not (string-match-p "。" text)))))
        t)
       ;; Short pure-action lines: download app, check-in, subscribe, complain, fix.
       ((and (<= (length text) 40)
             (not (string-match-p "。." text))
             (or (string-match-p "下载.*\\(?:app\\|客户端\\|应用\\)" text)
                 (string-match-p "签到.*\\(?:金币\\|积分\\|豪礼\\|领\\|赚\\)" text)
                 (and (<= (length text) 24)
                      (string-match-p
                       "\\`\\(?:点击\\|立即\\|免费\\|我要\\)?\\(?:投诉\\|举报\\|纠错\\|订阅\\|签到\\|分享到?\\)"
                       text))))
        t)
       (t nil)))))

(defun etaf-web--link-heavy-block-p (node)
  "Return non-nil when paragraph/list NODE has >= 3 links and minimal prose."
  (when (and (etaf-web--node-p node)
             (or (memq (dom-tag node) '(ul ol))
                 (and (memq (dom-tag node) '(p div))
                      (not (etaf-web--has-block-child-p node))))
             (not (etaf-web--find-first
                   node (lambda (n) (memq (dom-tag n) '(pre table code))))))
    (let* ((links (etaf-web--find-all node (lambda (n) (eq (dom-tag n) 'a))))
           (text (etaf-web--clean-text node))
           (total-no-ws (length (replace-regexp-in-string "[ \t\n\r]+" "" text)))
           (link-len (etaf-web--link-text-length node))
           (non-link-raw (etaf-web--non-link-text node))
           (non-link-words (replace-regexp-in-string
                            "[^[:alnum:]\u4e00-\u9fff]+" "" non-link-raw)))
      (and (>= (length links) 3)
           (> total-no-ws 0)
           (>= (/ (float link-len) total-no-ws) 0.85)
           (<= (length non-link-words) 15)))))

(defun etaf-web--nav-chrome-p (node)
  "Return non-nil when DOM NODE is nav chrome whose adjacent `<hr>' is noise."
  (when (etaf-web--node-p node)
    (let ((tag (dom-tag node))
          (role (downcase (string-trim (or (etaf-web--attr node 'role) ""))))
          (tokens (etaf-web--class-tokens node)))
      (or (eq tag 'nav)
          (equal role "navigation")
          (cl-some (lambda (tok)
                     (string-match-p
                      "\\`\\(?:nav\\|navbar\\|navigation\\|nav-panel\\|navpanel\\|node-nav\\)\\'"
                      tok))
                   tokens)
          (etaf-web--makeinfo-nav-block-p node)
          (etaf-web--breadcrumb-block-p node)))))

(defun etaf-web--interactive-form-p (node)
  "Return non-nil when `<form>' NODE is a short interactive UI widget.
Prunes search boxes, login forms and vote polls while leaving full-page
wrapper forms (e.g. ASP.NET WebForms) intact."
  (when (and (etaf-web--node-p node)
             (eq (dom-tag node) 'form)
             (not (etaf-web--contains-landmark-p node)))
    (and (<= (length (etaf-web--clean-text node)) 600)
         (not (etaf-web--find-first
               node (lambda (n) (memq (dom-tag n) '(pre table h1)))))
         (etaf-web--find-first
          node (lambda (n) (memq (dom-tag n) '(input select textarea button)))))))

(defun etaf-web--inline-hidden-p (node)
  "Return non-nil when NODE's inline `style' hides it via display/visibility."
  (when-let* ((style (etaf-web--attr node 'style)))
    (let ((case-fold-search t))
      (string-match-p
       "\\(?:\\`\\|[; \t]\\)\\(?:display[ \t]*:[ \t]*none\\|visibility[ \t]*:[ \t]*hidden\\)\\b"
       style))))

(defun etaf-web--search-bar-block-p (node)
  "Return non-nil when non-form block NODE is a short text/search input bar."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div section aside))
             (not (etaf-web--contains-landmark-p node)))
    (and (< (length (etaf-web--clean-text node)) 80)
         (not (etaf-web--find-first
               node (lambda (n) (memq (dom-tag n) '(p pre table h1 h2)))))
         (etaf-web--find-first
          node
          (lambda (n)
            (and (eq (dom-tag n) 'input)
                 (member (downcase (string-trim (or (etaf-web--attr n 'type) "")))
                         '("" "text" "search"))))))))

(defun etaf-web--punct-only-block-p (node)
  "Return non-nil when leaf block NODE holds only visual divider punctuation."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div p span li))
             (not (etaf-web--has-block-child-p node))
             (not (etaf-web--find-first
                   node (lambda (n) (memq (dom-tag n) '(img picture hr input))))))
    (let ((text (etaf-web--clean-text node)))
      (and (not (string-empty-p text))
           (string-match-p "\\`[|｜·•/\\\\—–-]+\\'" text)))))

(defun etaf-web--boilerplate-node-p (node inside-primary)
  "Return non-nil when DOM NODE should be pruned as page chrome.
INSIDE-PRIMARY is non-nil once traversal is inside the chosen article/main."
  (when (etaf-web--node-p node)
    (let* ((tag (dom-tag node))
           (block-like (memq tag etaf-web--block-tags))
           (role (downcase (string-trim (or (etaf-web--attr node 'role) ""))))
           (aria-label (downcase (string-trim (or (etaf-web--attr node 'aria-label) ""))))
           (tokens (etaf-web--class-tokens node))
           (hidden (or (assq 'hidden (dom-attributes node))
                       (equal (downcase (or (etaf-web--attr node 'aria-hidden) ""))
                              "true")
                       (etaf-web--inline-hidden-p node)))
           (layout-widget (or (etaf-web--tablist-node-p node)
                              (etaf-web--tabpanel-node-p node)
                              (etaf-web--tabs-class-p node)
                              (etaf-web--steps-class-p node)
                              (etaf-web--timeline-class-p node)
                              (etaf-web--card-grid-class-p node))))
      (cond
       ((memq tag '(html body article main)) nil)
       ((etaf-web--callout-kind node) nil)
       ((etaf-web--footnote-container-p node) nil)
       ;; Tab controls and inactive `hidden' tabpanels belong to document UI.
       ((member role '("tablist" "tab" "tabpanel")) nil)
       ((etaf-web--tabpanel-node-p node) nil)
       ((etaf-web--contains-landmark-p node) nil)
       (hidden t)
       ((memq tag etaf-web--boilerplate-tags) t)
       ((and (eq tag 'header) (not inside-primary)) t)
       ((member role etaf-web--boilerplate-roles) t)
       ((string-match-p "breadcrumb\\|crumbs?" aria-label) t)
       ((cl-some (lambda (tok)
                   (and (not (and etaf-web--preserve-comments
                                  (string-match-p "comment" tok)))
                        (or (and block-like
                                 (or (string-match-p etaf-web--boilerplate-token-regexp tok)
                                     (string-match-p etaf-web--noise-tag-token-regexp tok)))
                            (string-match-p etaf-web--noise-container-substr-regexp tok))))
                 tokens)
        t)
       (layout-widget nil)
       ((etaf-web--interactive-form-p node) t)
       ((etaf-web--search-bar-block-p node) t)
       ((etaf-web--punct-only-block-p node) t)
       ((etaf-web--button-only-block-p node) t)
       ((etaf-web--noise-section-container-p node) t)
       ((etaf-web--makeinfo-nav-block-p node) t)
       ((etaf-web--breadcrumb-block-p node) t)
       ((etaf-web--decorative-anchor-block-p node) t)
       ((etaf-web--action-noise-block-p node) t)
       ((and (or (not inside-primary)
                 (not (memq tag '(ul ol))))
             (etaf-web--link-heavy-block-p node))
        t)
       (t nil)))))

(defun etaf-web--next-nonblank-node (nodes)
  "Return first non-blank DOM node in NODES, or nil."
  (cl-find-if (lambda (n)
                (not (and (stringp n) (string-blank-p n))))
              nodes))

(defun etaf-web--drop-trailing-orphan-heading (kept next-level)
  "Drop a trailing heading in reversed KEPT if NEXT-LEVEL closes its section.
NEXT-LEVEL is nil at end of parent, or the heading level of the next heading.
Only called when a pruned sibling directly emptied that heading's section."
  (let ((scan kept))
    (while (and scan (stringp (car scan)) (string-blank-p (car scan)))
      (setq scan (cdr scan)))
    (let ((lvl (and scan (etaf-web--heading-level (car scan)))))
      (if (and lvl (>= lvl 2) (or (null next-level) (<= next-level lvl)))
          (cdr scan)
        kept))))

(defun etaf-web--pruned-node-substantive-p (pruned)
  "Return non-nil when PRUNED child holds content worth keeping."
  (and pruned
       (or (not (etaf-web--node-p pruned))
           (not (memq (dom-tag pruned) '(div section ul ol dl)))
           (not (string-empty-p (etaf-web--clean-text pruned)))
           (etaf-web--find-first
            pruned (lambda (n) (memq (dom-tag n) '(img picture hr input)))))))

(defun etaf-web--nav-adjacent-hr-p (child prev-was-nav rest primary)
  "Return non-nil when `<hr>' CHILD immediately borders nav chrome."
  (and (etaf-web--node-p child)
       (eq (dom-tag child) 'hr)
       (or prev-was-nav
           (let ((next (etaf-web--next-nonblank-node rest)))
             (and next
                  (etaf-web--boilerplate-node-p next primary)
                  (etaf-web--nav-chrome-p next))))))

(defun etaf-web--prune-boilerplate (node &optional inside-primary)
  "Return a copy of NODE with navigation, sidebars, footers and ads removed.
Drops `<hr>' immediately adjacent to pruned nav chrome, drops noise-titled
sections (`h2'–`h4') up to the next peer or higher heading, and removes
headings whose following body was completely pruned away."
  (cond
   ((stringp node) node)
   ((not (etaf-web--node-p node)) nil)
   ((etaf-web--boilerplate-node-p node inside-primary) nil)
   (t
    (let* ((tag (dom-tag node))
           (primary (or inside-primary (memq tag '(article main))))
           (kept nil)
           (prev-was-nav nil)
           (pruned-after-heading nil)
           (skip-section-level nil)
           (rest (dom-children node)))
      (while rest
        (let ((child (pop rest)))
          (cond
           (skip-section-level
            (let ((lvl (etaf-web--heading-level child)))
              (when (and lvl (<= lvl skip-section-level))
                (setq skip-section-level nil)
                (push child rest))))
           ((and (stringp child) (string-blank-p child))
            (push child kept))
           ((etaf-web--noise-heading-level child)
            (when pruned-after-heading
              (setq kept (etaf-web--drop-trailing-orphan-heading
                          kept (etaf-web--noise-heading-level child))
                    pruned-after-heading nil))
            (setq skip-section-level (etaf-web--noise-heading-level child)
                  prev-was-nav nil))
           ((etaf-web--boilerplate-node-p child primary)
            (setq prev-was-nav (etaf-web--nav-chrome-p child)
                  pruned-after-heading t))
           ((etaf-web--nav-adjacent-hr-p child prev-was-nav rest primary)
            (setq prev-was-nav nil))
           (t
            (when-let* ((lvl (etaf-web--heading-level child)))
              (when pruned-after-heading
                (setq kept (etaf-web--drop-trailing-orphan-heading kept lvl))))
            (setq prev-was-nav nil)
            (let ((pruned (etaf-web--prune-boilerplate child primary)))
              (if (etaf-web--pruned-node-substantive-p pruned)
                  (progn
                    (setq pruned-after-heading nil)
                    (push pruned kept))
                (setq pruned-after-heading t)))))))
      (when pruned-after-heading
        (setq kept (etaf-web--drop-trailing-orphan-heading kept nil)))
      (cons tag (cons (dom-attributes node) (nreverse kept)))))))

(defun etaf-web--link-text-length (node)
  "Return total character count of text inside `<a>' elements under NODE."
  (cond
   ((stringp node) 0)
   ((not (etaf-web--node-p node)) 0)
   ((eq (dom-tag node) 'a) (length (etaf-web--clean-text node)))
   (t (cl-loop for child in (dom-children node)
               sum (etaf-web--link-text-length child)))))

(defun etaf-web--non-link-length (node)
  "Return non-link plain-text character count under DOM NODE."
  (max 0 (- (length (etaf-web--clean-text node))
            (etaf-web--link-text-length node))))

(defun etaf-web--link-density (node)
  "Return fraction of plain text inside `<a>' links under NODE (0.0..1.0)."
  (let ((total (length (etaf-web--clean-text node))))
    (if (> total 0)
        (min 1.0 (/ (float (etaf-web--link-text-length node)) total))
      0.0)))

(defun etaf-web--direct-inline-text (node)
  "Return plain text owned directly by NODE (excluding child block elements)."
  (let ((parts nil))
    (cl-labels
        ((walk (n)
           (cond
            ((stringp n) (push n parts))
            ((not (etaf-web--node-p n)) nil)
            ((eq (dom-tag n) 'br) (push " " parts))
            ((memq (dom-tag n) etaf-web--block-tags) nil)
            (t (dolist (c (dom-children n)) (walk c))))))
      (dolist (c (dom-children node)) (walk c)))
    (string-trim (etaf-web--collapse-ws (mapconcat #'identity (nreverse parts) "")))))

(defun etaf-web--punct-count (text)
  "Count sentence and clause punctuation marks in TEXT (ASCII and CJK)."
  (let ((count 0)
        (pos 0))
    (while (string-match "[,.;:!?，。；：！？、]" text pos)
      (setq count (1+ count)
            pos (match-end 0)))
    count))

(defun etaf-web--content-unit-score (node)
  "Return bottom-up textual richness score for leaf content unit NODE, or nil.
Scores `<p>', `<pre>', `<blockquote>' and block cells (`<div>', `<td>', `<li>')
that directly hold substantive prose, using punctuation density, CJK-weighted
length and continuous link-density damping with zero class/id assumptions."
  (when (etaf-web--node-p node)
    (let* ((tag (dom-tag node))
           (text (cond
                  ((memq tag '(p pre blockquote)) (etaf-web--clean-text node))
                  ((memq tag '(div td li)) (etaf-web--direct-inline-text node))
                  (t nil))))
      (when text
        (let* ((compact (replace-regexp-in-string "[ \t\n\r]+" "" text))
               (cjk 0)
               (i 0)
               (clen (length compact)))
          (while (< i clen)
            (let ((ch (aref compact i)))
              (when (and (>= ch #x3400) (<= ch #x9fff))
                (setq cjk (1+ cjk))))
            (setq i (1+ i)))
          (when (>= (+ clen cjk) 25)
            (let* ((total (length text))
                   (link-len (if (memq tag '(p pre blockquote))
                                 (etaf-web--link-text-length node)
                               (cl-loop for c in (dom-children node)
                                        when (and (etaf-web--node-p c)
                                                  (not (memq (dom-tag c) etaf-web--block-tags)))
                                        sum (etaf-web--link-text-length c))))
                   (non-link (max 0 (- total link-len)))
                   (link-ratio (if (> total 0) (min 1.0 (/ (float link-len) total)) 0.0))
                   (punct (etaf-web--punct-count text))
                   (base (+ 1.0 (min 15.0 (float punct))
                            (min 8.0 (/ (float (+ non-link cjk)) 60.0)))))
              (* base (max 0.1 (- 1.0 link-ratio))))))))))

(defun etaf-web--credit-container-ancestors (node ancestors unit-score scores candidates)
  "Propagate UNIT-SCORE from NODE up container ANCESTORS into SCORES.
Return updated CANDIDATES list."
  (let ((targets (if (memq (dom-tag node) '(div section main article td))
                     (cons node ancestors)
                   ancestors))
        (depth 0))
    (dolist (anc targets)
      (when (memq (dom-tag anc) '(div section main article td body))
        (when (<= depth 5)
          (let ((weight (cond
                         ((= depth 0) 1.0)
                         ((= depth 1) 0.9)
                         ((= depth 2) 0.75)
                         ((= depth 3) 0.4)
                         (t (/ 1.0 (* 2.0 depth))))))
            (unless (gethash anc scores)
              (push anc candidates))
            (puthash anc (+ (gethash anc scores 0.0) (* unit-score weight))
                     scores)))
        (setq depth (1+ depth)))))
  candidates)

(defun etaf-web--ascend-main-candidate (best root parent-of)
  "Ascend from BEST toward ROOT when parent holds sibling prose or page H1."
  (let ((cur best)
        (keep t))
    (while keep
      (setq keep nil)
      (let* ((par (gethash cur parent-of))
             (cur-len (length (etaf-web--clean-text cur)))
             (cur-ld (etaf-web--link-density cur)))
        (when (and par
                   (not (eq par root))
                   (memq (dom-tag par) '(div section main)))
          (let* ((par-len (length (etaf-web--clean-text par)))
                 (par-ld (etaf-web--link-density par))
                 (grow-ok (and (< cur-len 2500)
                               (>= par-len (* 2 (max 1 cur-len)))
                               (<= par-ld 0.48)
                               (<= (- par-ld cur-ld) 0.30)))
                 (op-sib-ok
                  (and (<= par-ld 0.45)
                       (<= (- par-ld cur-ld) 0.25)
                       (not (etaf-web--find-first
                             cur (lambda (n) (eq (dom-tag n) 'h1))))
                       (cl-some (lambda (s)
                                  (and (not (eq s cur))
                                       (< (etaf-web--link-density s) 0.40)
                                       (etaf-web--find-first
                                        s (lambda (n) (eq (dom-tag n) 'h1)))))
                                (etaf-web--element-children par)))))
            (when (or grow-ok op-sib-ok)
              (setq cur par
                    keep t))))))
    cur))

(defun etaf-web--pick-main-candidate (root)
  "Select the primary content container under pruned ROOT via bottom-up scoring.
Propagates leaf content-unit scores upward with geometric distance decay,
applies continuous `(1 - link-density)' scaling, and ascends from an isolated
sub-box when its enclosing container holds substantial low-link-density
siblings (such as topic + replies or multi-article feeds)."
  (let ((scores (make-hash-table :test #'eq))
        (parent-of (make-hash-table :test #'eq))
        (candidates nil))
    (cl-labels
        ((walk (node ancestors)
           (when (etaf-web--node-p node)
             (when (car ancestors)
               (puthash node (car ancestors) parent-of))
             (when-let* ((unit-score (etaf-web--content-unit-score node)))
               (setq candidates
                     (etaf-web--credit-container-ancestors
                      node ancestors unit-score scores candidates)))
             (let ((next-anc (cons node ancestors)))
               (dolist (child (dom-children node))
                 (walk child next-anc))))))
      (walk root nil))
    (let ((best root)
          (best-score -1.0))
      (dolist (cand candidates)
        (let* ((raw (gethash cand scores 0.0))
               (final (* raw (max 0.1 (- 1.0 (etaf-web--link-density cand))))))
          (when (> final best-score)
            (setq best cand
                  best-score final))))
      (etaf-web--ascend-main-candidate best root parent-of))))

(defun etaf-web--sibling-prose-p (node)
  "Return non-nil when sibling NODE holds substantive prose or page H1."
  (or (and (memq (dom-tag node) '(p h1 pre blockquote figure))
           (>= (length (etaf-web--clean-text node)) 30))
      (and (< (etaf-web--link-density node) 0.40)
           (etaf-web--find-first node (lambda (n) (eq (dom-tag n) 'h1))))
      (and (>= (etaf-web--non-link-length node) 200)
           (< (etaf-web--link-density node) 0.20))))

(defun etaf-web--tighten-step (cur)
  "Return dominant child of CUR if chrome siblings can be shed, else nil."
  (when (and (etaf-web--node-p cur) (not (eq (dom-tag cur) 'article)))
    (let* ((elems (etaf-web--element-children cur))
           (total-nl (etaf-web--non-link-length cur))
           (cur-ld (etaf-web--link-density cur))
           (best-child nil)
           (best-nl -1))
      (dolist (c elems)
        (when (memq (dom-tag c) '(div section main article td tbody tr table))
          (let ((nl (etaf-web--non-link-length c)))
            (when (> nl best-nl)
              (setq best-child c best-nl nl)))))
      (when (and best-child (> total-nl 0))
        (let* ((siblings (cl-remove best-child elems :count 1 :test #'eq))
               (sib-text-len (cl-loop for s in siblings
                                      sum (length (etaf-web--clean-text s))))
               (sib-link-len (cl-loop for s in siblings
                                      sum (etaf-web--link-text-length s)))
               (sib-ld (if (> sib-text-len 0)
                           (/ (float sib-link-len) sib-text-len)
                         0.0))
               (sib-has-prose (cl-some #'etaf-web--sibling-prose-p siblings))
               (sib-has-media
                (cl-some (lambda (s)
                           (etaf-web--find-first
                            s (lambda (n) (memq (dom-tag n) '(img picture)))))
                         siblings))
               (sib-has-form
                (cl-some (lambda (s)
                           (etaf-web--find-first
                            s (lambda (n) (memq (dom-tag n) '(form input select)))))
                         siblings))
               (share (/ (float best-nl) total-nl))
               (child-ld (etaf-web--link-density best-child))
               (transparent
                (and (>= share 0.96) (< sib-text-len 20) (not sib-has-media)))
               (chrome-shed
                (and (memq (dom-tag best-child) '(div section main article td))
                     (>= best-nl 200)
                     (>= share 0.75)
                     (not sib-has-prose)
                     (<= child-ld (+ cur-ld 0.03))
                     (or (>= sib-ld 0.30)
                         (<= (- total-nl best-nl) (* 0.15 total-nl))
                         sib-has-form))))
          (when (or transparent chrome-shed)
            best-child))))))

(defun etaf-web--tighten-main-node (node)
  "Descend from NODE into a dominant content child when siblings are chrome.
Unwraps single-child wrappers and sheds header/sidebar siblings whenever one
child container holds >= 75% of NODE's non-link prose without shedding direct
prose siblings, purely from DOM structure and link density."
  (let ((cur node)
        (next nil))
    (while (setq next (etaf-web--tighten-step cur))
      (setq cur next))
    cur))

(defun etaf-web--embedded-article-container-p (node)
  "Return non-nil when DOM NODE is an embed/chrome container for `<article>'.
Prevents embedded cards such as `<aside class=\"onebox\"><article
class=\"onebox-body\">' or comments from hijacking main-content extraction."
  (when (etaf-web--node-p node)
    (or (memq (dom-tag node) '(aside nav header footer blockquote dialog))
        (let ((tokens (etaf-web--class-tokens node)))
          (cl-some (lambda (tok)
                     (string-match-p
                      "\\`\\(?:onebox\\|onebox-body\\|embed\\|embedded\\|preview\\|comment\\|comments\\|reply\\|widget\\|promo\\|teaser\\|card\\)\\'"
                      tok))
                   tokens)))))

(defun etaf-web--primary-articles (root)
  "Collect primary `<article>' landmarks under ROOT, excluding embedded cards."
  (let (acc)
    (cl-labels
        ((walk (node)
           (when (etaf-web--node-p node)
             (unless (etaf-web--embedded-article-container-p node)
               (if (eq (dom-tag node) 'article)
                   (push node acc)
                 (dolist (c (dom-children node))
                   (walk c)))))))
      (walk root))
    (nreverse acc)))

(defun etaf-web--prune-with-discussion-fallback (node inside-primary allow-fallback)
  "Prune boilerplate from NODE; keep comments when it is a discussion page.
When ALLOW-FALLBACK is non-nil and default pruning leaves very little text
while preserving comment containers recovers >= 3x more substantive prose,
returns the comment-preserving tree."
  (let* ((base (etaf-web--prune-boilerplate node inside-primary))
         (base-len (length (etaf-web--clean-text base))))
    (if (and allow-fallback (< base-len 1400))
        (let* ((with-cmts (let ((etaf-web--preserve-comments t))
                            (etaf-web--prune-boilerplate node inside-primary)))
               (with-len (length (etaf-web--clean-text with-cmts))))
          (if (and (or (>= with-len 1200)
                       (and (< base-len 200) (>= with-len 400)))
                   (>= with-len (* 3 (max 120 base-len))))
              with-cmts
            base))
      base)))

(defun etaf-web--multi-article-feed-container (root)
  "Return the tightest container in ROOT holding >= 3 `<article>' cards, or nil."
  (let ((best nil)
        (best-len most-positive-fixnum))
    (cl-labels
        ((walk (node)
           (when (etaf-web--node-p node)
             (when (memq (dom-tag node) '(div section main ul ol))
               (let ((direct-arts
                      (cl-count-if (lambda (c)
                                     (and (etaf-web--node-p c)
                                          (eq (dom-tag c) 'article)))
                                   (dom-children node))))
                 (when (>= direct-arts 3)
                   (let ((len (length (etaf-web--clean-text node))))
                     (when (and (> len 200) (< len best-len))
                       (setq best node best-len len))))))
             (dolist (c (dom-children node))
               (walk c)))))
      (walk root))
    best))

(defun etaf-web--extract-main (dom)
  "Return (MAIN . FOOTNOTE-ROOTS) extracted from sanitized DOM.
Prefers a dominant primary `<article>' or `<main>' landmark when present,
otherwise uses bottom-up Readability content scoring, then tightens wrappers to
drop sidebar and header chrome."
  (let* ((body (or (etaf-web--find-first dom (lambda (n) (eq (dom-tag n) 'body)))
                   dom))
         (articles (etaf-web--primary-articles body))
         (mains (etaf-web--find-all
                 body (lambda (n)
                        (and (not (etaf-web--embedded-article-container-p n))
                             (or (eq (dom-tag n) 'main)
                                 (equal (downcase (or (etaf-web--attr n 'role) ""))
                                        "main"))))))
         (pruned-body (etaf-web--prune-with-discussion-fallback
                       body nil (and (null articles) (null mains))))
         (fn-roots (etaf-web--find-all pruned-body #'etaf-web--footnote-container-p))
         (pruned-main (and mains
                           (etaf-web--prune-with-discussion-fallback
                            (car mains) t (null articles))))
         (main-len (if pruned-main (length (etaf-web--clean-text pruned-main)) 0))
         (body-len (length (etaf-web--clean-text pruned-body)))
         (best-art nil)
         (best-art-len -1))
    (dolist (art articles)
      (let* ((pruned (etaf-web--prune-boilerplate art t))
             (len (length (etaf-web--clean-text pruned))))
        (when (> len best-art-len)
          (setq best-art pruned best-art-len len))))
    (let* ((picked
            (cond
             ((and best-art pruned-main)
              (if (or (<= main-len 120)
                      (>= best-art-len (* 0.55 main-len)))
                  best-art
                pruned-main))
             (best-art
              (if (or (<= body-len 200)
                      (>= best-art-len (* 0.45 body-len)))
                  best-art
                (or (and (>= (length articles) 3)
                         (etaf-web--multi-article-feed-container pruned-body))
                    (etaf-web--pick-main-candidate pruned-body))))
             (pruned-main pruned-main)
             (t
              (etaf-web--pick-main-candidate pruned-body))))
           (chosen (if (eq picked best-art)
                       picked
                     (etaf-web--tighten-main-node (or picked pruned-body)))))
      (cons (or chosen pruned-body) fn-roots))))

;;; ---------------------------------------------------------------------------
;;; Footnote collection & stripping
;;; ---------------------------------------------------------------------------

(defun etaf-web--footnote-backref-p (node)
  "Return non-nil when DOM NODE is a footnote back-reference link."
  (when (and (etaf-web--node-p node) (eq (dom-tag node) 'a))
    (let ((role (downcase (or (etaf-web--attr node 'role) "")))
          (classes (etaf-web--class-list node))
          (text (etaf-web--clean-text node)))
      (or (member role '("doc-backlink"))
          (cl-some (lambda (c) (string-match-p "backref\\|reversefootnote" c))
                   classes)
          (string-match-p "\\`[↩↵↑^]+\\'" text)))))

(defun etaf-web--strip-backrefs (node)
  "Return copy of DOM NODE without footnote back-reference links."
  (cond
   ((stringp node) node)
   ((not (etaf-web--node-p node)) nil)
   ((etaf-web--footnote-backref-p node) nil)
   (t
    (cons (dom-tag node)
          (cons (dom-attributes node)
                (delq nil (mapcar #'etaf-web--strip-backrefs
                                  (dom-children node))))))))

(defun etaf-web--collect-footnote-defs (main-node fn-roots)
  "Return hash table mapping footnote anchor ID to raw DOM children."
  (let ((table (make-hash-table :test #'equal))
        (containers (append (etaf-web--find-all
                             main-node #'etaf-web--footnote-container-p)
                            fn-roots)))
    (dolist (container containers)
      (dolist (item (etaf-web--find-all
                     container (lambda (n) (memq (dom-tag n) '(li div p)))))
        (let ((id (etaf-web--attr item 'id)))
          (when (and id (not (string-empty-p id)) (not (gethash id table)))
            (puthash id (etaf-web--strip-backrefs item) table)))))
    ;; Also pick up `<li id="fn...">` anywhere in MAIN-NODE even without wrapper.
    (dolist (item (etaf-web--find-all
                   main-node
                   (lambda (n)
                     (and (eq (dom-tag n) 'li)
                          (let ((id (or (etaf-web--attr n 'id) "")))
                            (string-match-p "\\`\\(?:fn\\|footnote\\|endnote\\|cite_note\\)"
                                            (downcase id)))))))
      (let ((id (etaf-web--attr item 'id)))
        (unless (gethash id table)
          (puthash id (etaf-web--strip-backrefs item) table))))
    table))


(provide 'etaf-web-compile-readability)
;;; etaf-web-compile-readability.el ends here
