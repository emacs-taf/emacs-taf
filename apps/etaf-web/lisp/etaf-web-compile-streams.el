;;; etaf-web-compile-streams.el --- Steps, timelines, meta lists & entry streams -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Sequence containers (steps, timelines), short metadata clustering, and
;; repeated entry-stream emission for `etaf-web'.

;;; Code:

(require 'cl-lib)
(require 'dom)
(require 'subr-x)
(require 'etaf-web-compile-sanitize)
(require 'etaf-web-compile-inline)
(require 'etaf-web-compile-containers)

(defun etaf-web--step-number-node-p (node)
  "Return non-nil when DOM NODE is a standalone step-number badge."
  (when (and (etaf-web--node-p node)
             (not (memq (dom-tag node) '(h1 h2 h3 h4 h5 h6 pre table))))
    (let ((text (etaf-web--clean-text node))
          (tokens (etaf-web--class-tokens node)))
      (and (not (string-empty-p text))
           (<= (length text) 16)
           (or (string-match-p
                "\\`\\(?:step[ \t]*\\)?[0-9]+[.)]?\\'\\|\\`第[ \t]*[0-9]+[ \t]*步\\'"
                (downcase text))
               (and (cl-some (lambda (tok)
                               (string-match-p
                                "num\\|number\\|index\\|badge\\|counter\\|order"
                                tok))
                             tokens)
                    (string-match-p "[0-9]" text)))))))

(defun etaf-web--strip-step-prefix (title)
  "Remove redundant leading step numbering from TITLE when text remains."
  (let ((cleaned
         (cond
          ((string-match
            "\\`\\(?:[Ss]tep[ \t]+[0-9]+[ \t]*[:.)—–-]*[ \t]*\\|[0-9]+[.)][ \t]+\\|[0-9]+[ \t]*[—–:-][ \t]+\\|第[ \t]*[0-9]+[ \t]*步[：:. \t]*\\)\\(.+\\)\\'"
            title)
           (string-trim (match-string 1 title)))
          (t title))))
    (if (string-empty-p cleaned) title cleaned)))

(defun etaf-web--step-item-numbered-p (item)
  "Return non-nil when step ITEM carries an explicit step number."
  (or (etaf-web--attr item 'data-step)
      (etaf-web--attr item 'value)
      (cl-some #'etaf-web--step-number-node-p (etaf-web--element-children item))
      (let ((text (downcase (etaf-web--clean-text item))))
        (string-match-p
         "\\`\\(?:step[ \t]+[0-9]+\\|[0-9]+[.)][ \t]\\|0[1-9][ \t]\\|第[ \t]*[0-9]+[ \t]*步\\|[①②③④⑤⑥⑦⑧⑨⑩]\\)"
         text))))

(defun etaf-web--extract-sequence-items (node)
  "Return `(LEADING-HEADING ITEMS ORDERED-P)' for sequence container NODE."
  (if (memq (dom-tag node) '(ol ul))
      (list nil
            (cl-remove-if-not (lambda (c) (and (etaf-web--node-p c)
                                               (eq (dom-tag c) 'li)))
                              (dom-children node))
            (eq (dom-tag node) 'ol))
    (let* ((elems (etaf-web--element-children node))
           (first (car elems))
           (heading (when (and first (memq (dom-tag first) '(h2 h3 h4 header)))
                      first))
           (rest (if heading (cdr elems) elems)))
      (cond
       ((and (= (length rest) 1) (memq (dom-tag (car rest)) '(ol ul)))
        (list heading
              (cl-remove-if-not (lambda (c) (and (etaf-web--node-p c)
                                                 (eq (dom-tag c) 'li)))
                                (dom-children (car rest)))
              (eq (dom-tag (car rest)) 'ol)))
       ((and (= (length rest) 1)
             (memq (dom-tag (car rest)) '(div section))
             (>= (length (etaf-web--element-children (car rest))) 2))
        (list heading (etaf-web--element-children (car rest)) nil))
       (t (list heading rest nil))))))

(defun etaf-web--extract-step-entry (item ctx)
  "Extract `(TITLE . BODY)' for one step ITEM under CTX, or nil."
  (let* ((children (cl-remove-if #'etaf-web--step-number-node-p
                                 (etaf-web--significant-children item)))
         (res (etaf-web--extract-title-and-body children ctx nil))
         (title nil)
         (body-nodes nil))
    (cond
     (res
      (setq title (nth 0 res)
            body-nodes (nth 2 res)))
     ;; Element with title/heading/label class.
     ((let ((tidx (cl-position-if
                   (lambda (c)
                     (and (etaf-web--node-p c)
                          (cl-some (lambda (cls)
                                     (string-match-p "title\\|heading\\|label\\|name" cls))
                                   (etaf-web--class-list c))))
                   children)))
        (when tidx
          (setq title (etaf-web--sanitize-attr-value
                       (etaf-web--clean-text (nth tidx children)))
                body-nodes (append (cl-subseq children 0 tidx)
                                   (cl-subseq children (1+ tidx))))
          t)))
     ;; Plain `<li>' or simple step: first block/paragraph is title, rest is body.
     ((and children (etaf-web--node-p (car children))
           (memq (dom-tag (car children)) '(p div span))
           (> (length children) 1))
      (setq title (etaf-web--sanitize-attr-value
                   (etaf-web--clean-text (car children)))
            body-nodes (cdr children)))
     (t
      (setq title (etaf-web--sanitize-attr-value (etaf-web--clean-text item))
            body-nodes nil)))
    (setq title (etaf-web--sanitize-attr-value (etaf-web--strip-step-prefix title)))
    (when (and title (not (string-empty-p title)))
      (cons title (etaf-web--ctx-emit-children body-nodes ctx)))))

(defun etaf-web--try-emit-steps (node ctx)
  "Compile a steps/stepper/how-it-works container into `:::steps', or nil."
  (when (etaf-web--steps-class-p node)
    (let* ((seq-info (etaf-web--extract-sequence-items node))
           (heading (nth 0 seq-info))
           (items (nth 1 seq-info))
           (ordered-p (nth 2 seq-info))
           (numbered-count (cl-count-if #'etaf-web--step-item-numbered-p items)))
      (when (and (>= (length items) 2)
                 (or ordered-p (>= numbered-count 2)))
        (let ((steps (delq nil
                           (mapcar (lambda (it) (etaf-web--extract-step-entry it ctx))
                                   items))))
          (when (>= (length steps) 2)
            (let* ((hdr-md (and heading (etaf-web--ctx-emit-block heading ctx)))
                   (steps-md
                    (concat ":::steps {list-style=\"decimal\"}\n"
                            (mapconcat
                             (lambda (st)
                               (if (string-empty-p (cdr st))
                                   (format ":::step {title=\"%s\"}\n:::" (car st))
                                 (format ":::step {title=\"%s\"}\n%s\n:::"
                                         (car st) (cdr st))))
                             steps "\n")
                            "\n:::")))
              (if (and hdr-md (not (string-empty-p hdr-md)))
                  (concat hdr-md "\n\n" steps-md)
                steps-md))))))))

(defun etaf-web--timeline-time-node-p (node)
  "Return non-nil when DOM NODE represents a timeline event timestamp."
  (when (etaf-web--node-p node)
    (let ((text (etaf-web--clean-text node)))
      (and (not (string-empty-p text))
           (<= (length text) 40)
           (or (eq (dom-tag node) 'time)
               (cl-some (lambda (cls)
                          (string-match-p
                           "\\(?:\\`\\|[-_]\\)\\(?:time\\|date\\|year\\|timestamp\\|period\\)\\(?:\\'\\|[-_]\\)"
                           cls))
                        (etaf-web--class-list node)))))))

(defun etaf-web--extract-timeline-entry (item ctx)
  "Extract `(:title :time :body)' for one timeline ITEM under CTX, or nil."
  (let* ((sig (etaf-web--significant-children item))
         (time-node (cl-find-if #'etaf-web--timeline-time-node-p sig))
         (time-str (and time-node
                        (etaf-web--sanitize-attr-value
                         (etaf-web--clean-text time-node))))
         (rest (if time-node (cl-remove time-node sig :count 1 :test #'eq) sig))
         (res (etaf-web--extract-title-and-body rest ctx nil))
         (title nil)
         (body-nodes nil))
    (cond
     (res
      (setq title (nth 0 res)
            body-nodes (nth 2 res)))
     ((let ((tidx (cl-position-if
                   (lambda (c)
                     (and (etaf-web--node-p c)
                          (cl-some (lambda (cls)
                                     (string-match-p "title\\|heading\\|label" cls))
                                   (etaf-web--class-list c))))
                   rest)))
        (when tidx
          (setq title (etaf-web--sanitize-attr-value
                       (etaf-web--clean-text (nth tidx rest)))
                body-nodes (append (cl-subseq rest 0 tidx)
                                   (cl-subseq rest (1+ tidx))))
          t)))
     ((and rest (etaf-web--node-p (car rest))
           (memq (dom-tag (car rest)) '(p div span))
           (> (length rest) 1))
      (setq title (etaf-web--sanitize-attr-value (etaf-web--clean-text (car rest)))
            body-nodes (cdr rest)))
     (t
      (let ((fallback (etaf-web--sanitize-attr-value
                       (mapconcat #'etaf-web--plain-text rest " "))))
        (setq title (if (not (string-empty-p fallback)) fallback time-str)
              body-nodes nil))))
    (when (and title (not (string-empty-p title)))
      (list :title title
            :time (and time-str (not (string-empty-p time-str))
                       (not (equal time-str title))
                       time-str)
            :body (etaf-web--ctx-emit-children body-nodes ctx)))))

(defun etaf-web--format-timeline-event (ev)
  "Format one timeline event plist EV into a `:::event' block."
  (let ((attrs (concat (format "title=\"%s\"" (plist-get ev :title))
                       (when (plist-get ev :time)
                         (format " time=\"%s\"" (plist-get ev :time)))))
        (body (plist-get ev :body)))
    (if (string-empty-p body)
        (format ":::event {%s}\n:::" attrs)
      (format ":::event {%s}\n%s\n:::" attrs body))))

(defun etaf-web--try-emit-timeline (node ctx)
  "Compile a `timeline' container NODE into `:::timeline', or nil.
Requires >= 2 events with either an explicit timestamp or a substantive body
(> 15 chars), rejecting short counter/metadata bars."
  (when (etaf-web--timeline-class-p node)
    (let* ((seq-info (etaf-web--extract-sequence-items node))
           (heading (nth 0 seq-info))
           (items (nth 1 seq-info))
           (events (and (>= (length items) 2)
                        (delq nil
                              (mapcar (lambda (it)
                                        (etaf-web--extract-timeline-entry it ctx))
                                      items))))
           (substantive
            (cl-count-if
             (lambda (ev)
               (or (plist-get ev :time)
                   (> (length (string-trim (or (plist-get ev :body) ""))) 15)))
             events)))
      (when (and (>= (length events) 2) (>= substantive 2))
        (let* ((hdr-md (and heading (etaf-web--ctx-emit-block heading ctx)))
               (tl-md (concat ":::timeline\n"
                              (mapconcat #'etaf-web--format-timeline-event events "\n")
                              "\n:::")))
          (if (and hdr-md (not (string-empty-p hdr-md)))
              (concat hdr-md "\n\n" tl-md)
            tl-md))))))

;;; ---------------------------------------------------------------------------
;;; Short metadata clustering & repeated entry streams
;;; ---------------------------------------------------------------------------

(defun etaf-web--short-meta-node-p (node)
  "Return non-nil when NODE is a short horizontal metadata leaf block."
  (when (and (etaf-web--node-p node)
             (memq (dom-tag node) '(div span li))
             (not (etaf-web--callout-kind node))
             (not (etaf-web--footnote-container-p node))
             (not (etaf-web--find-first
                   node (lambda (n)
                          (memq (dom-tag n)
                                '(h1 h2 h3 h4 h5 h6 p pre code blockquote table
                                     figure img picture ul ol dl details
                                     hr br input))))))
    (let ((text (etaf-web--clean-text node)))
      (and (not (string-empty-p text))
           (<= (length text) 24)
           (not (string-match-p "\n" text))
           (or (< (length text) 6)
               (not (string-match-p "[。！？.!?]\\'" text)))))))

(defun etaf-web--render-single-line-inline (node ctx)
  "Render children of NODE under CTX if single-line non-empty, else nil."
  (let ((s (string-trim (etaf-web--emit-inlines (dom-children node) ctx))))
    (unless (or (string-empty-p s) (string-match-p "\n" s))
      s)))

(defun etaf-web--try-emit-meta-list (node ctx)
  "Collapse a flat 2–6 item metadata `<ul>' NODE into one ` · ' line, or nil."
  (when (and (not (etaf-web--ctx-in-card ctx))
             (etaf-web--node-p node)
             (eq (dom-tag node) 'ul))
    (let* ((items (cl-remove-if-not
                   (lambda (c) (and (etaf-web--node-p c) (eq (dom-tag c) 'li)))
                   (dom-children node)))
           (count (length items)))
      (when (and (<= 2 count) (<= count 6)
                 (cl-every #'etaf-web--short-meta-node-p items)
                 (not (cl-some (lambda (li)
                                 (etaf-web--find-first
                                  li (lambda (n) (memq (dom-tag n) '(strong b)))))
                               items)))
        (let* ((plains (mapcar #'etaf-web--clean-text items))
               (total (cl-loop for s in plains sum (length s)))
               (has-stat (cl-some (lambda (s) (string-match-p "[0-9]" s)) plains)))
          (when (and (<= total 72) has-stat
                     (cl-every (lambda (s) (<= (length s) 20)) plains))
            (let ((rendered
                   (delq nil (mapcar (lambda (li)
                                       (etaf-web--render-single-line-inline li ctx))
                                     items))))
              (when (>= (length rendered) 2)
                (mapconcat #'identity rendered " · ")))))))))

(defun etaf-web--stream-title-valid-p (title)
  "Return non-nil when TITLE has valid length for a feed/index stream entry.
Uses a 2-char minimum for CJK titles (e.g. `记忆', `子代理') and 6-char minimum
for Latin-only titles."
  (and (stringp title)
       (<= (length title) 160)
       (if (string-match-p "[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]" title)
           (>= (length title) 2)
         (>= (length title) 6))))

(defun etaf-web--stream-title-link (item ctx)
  "Return `(TITLE-NODE TITLE HREF)' for primary article link in ITEM, or nil."
  (let* ((heading (etaf-web--find-first
                   item (lambda (n) (memq (dom-tag n) '(h2 h3 h4)))))
         (h-link (and heading
                      (etaf-web--find-first
                       heading (lambda (n) (eq (dom-tag n) 'a)))))
         (link (or h-link
                   (cl-find-if
                    (lambda (a)
                      (let ((t-str (etaf-web--clean-text a))
                            (href (etaf-web--attr a 'href)))
                        (and href (not (string-blank-p href))
                             (not (string-prefix-p "#" (string-trim href)))
                             (etaf-web--stream-title-valid-p t-str))))
                    (etaf-web--find-all
                     item (lambda (n) (eq (dom-tag n) 'a)))))))
    (when link
      (let ((title (etaf-web--clean-text link))
            (href (etaf-web--resolve-url (etaf-web--attr link 'href)
                                         (etaf-web--ctx-base-url ctx))))
        (when (and href (etaf-web--stream-title-valid-p title))
          (list (or heading link) title href))))))

(defun etaf-web--stream-leaf-piece (node title href ctx)
  "Classify leaf stream child NODE into `(summary . TEXT)', `(meta . TEXT)' or nil."
  (let ((txt (etaf-web--clean-text node)))
    (cond
     ((or (string-empty-p txt) (equal txt title)) nil)
     ((<= (length txt) 24)
      (when-let* ((md (etaf-web--render-single-line-inline node ctx)))
        (cons 'meta md)))
     (t
      (let ((sole-a (etaf-web--find-first node (lambda (x) (eq (dom-tag x) 'a)))))
        (if (and sole-a
                 (equal (etaf-web--clean-text sole-a) txt)
                 (equal (etaf-web--resolve-url (etaf-web--attr sole-a 'href)
                                               (etaf-web--ctx-base-url ctx))
                        href))
            (cons 'summary txt)
          (let ((md (etaf-web--trim-block-inlines
                     (etaf-web--emit-inlines (dom-children node) ctx))))
            (unless (string-empty-p md)
              (cons 'summary md)))))))))

(defun etaf-web--collect-stream-parts (item title-owner title href ctx)
  "Walk ITEM under CTX collecting `(SUMMARIES . METAS)' excluding TITLE-OWNER."
  (let ((summaries nil)
        (metas nil))
    (cl-labels
        ((walk (n)
           (cond
            ((or (not (etaf-web--node-p n))
                 (eq n title-owner)
                 (memq (dom-tag n) '(img picture figure)))
             nil)
            ((and (eq (dom-tag n) 'a)
                  (equal (etaf-web--resolve-url (etaf-web--attr n 'href)
                                                (etaf-web--ctx-base-url ctx))
                         href))
             (let ((txt (etaf-web--clean-text n)))
               (when (and (>= (length txt) 16) (not (equal txt title)))
                 (push txt summaries))))
            ((and (eq (dom-tag n) 'ul) (etaf-web--try-emit-meta-list n ctx))
             (push (etaf-web--try-emit-meta-list n ctx) metas))
            ((and (not (etaf-web--has-block-child-p n))
                  (memq (dom-tag n) '(div p span small li))
                  (not (etaf-web--find-first n (lambda (x) (eq x title-owner)))))
             (pcase (etaf-web--stream-leaf-piece n title href ctx)
               (`(meta . ,m) (push m metas))
               (`(summary . ,s) (push s summaries))))
            (t (dolist (c (dom-children n)) (walk c))))))
      (walk item))
    (cons (delete-dups (nreverse summaries)) (delete-dups (nreverse metas)))))

(defun etaf-web--extract-stream-entry (item ctx)
  "Extract `(:title :href :summary :meta)' from feed stream ITEM, or nil."
  (when (and (etaf-web--node-p item)
             (memq (dom-tag item) '(div article section li))
             (not (etaf-web--find-first
                   item (lambda (n) (memq (dom-tag n) '(pre table h1))))))
    (let* ((paras (etaf-web--find-all
                   item (lambda (n)
                          (and (eq (dom-tag n) 'p)
                               (>= (length (etaf-web--clean-text n)) 40)))))
           (total-len (length (etaf-web--clean-text item))))
      (when (and (<= (length paras) 2) (<= total-len 650))
        (when-let* ((tinfo (etaf-web--stream-title-link item ctx)))
          (let* ((title-owner (nth 0 tinfo))
                 (title (nth 1 tinfo))
                 (href (nth 2 tinfo))
                 (parts (etaf-web--collect-stream-parts
                         item title-owner title href ctx)))
            (list :title title :href href
                  :summaries (car parts) :metas (cdr parts))))))))

(defun etaf-web--format-stream-entry (en entry-hashes)
  "Format stream entry plist EN with heading prefix ENTRY-HASHES."
  (let ((parts (list (format "%s [%s](%s)"
                             entry-hashes
                             (etaf-web--escape-link-label (plist-get en :title))
                             (etaf-web--format-link-dest (plist-get en :href))))))
    (dolist (s (plist-get en :summaries))
      (push s parts))
    (when-let* ((ms (plist-get en :metas)))
      (push (mapconcat #'identity ms " · ") parts))
    (mapconcat #'identity (nreverse parts) "\n\n")))

(defun etaf-web--try-emit-entry-stream (node ctx)
  "Compile >= 3 homogeneous feed entries in NODE into structured items, or nil.
Supports an optional single leading section heading (`h2'–`h4' or `<header>')."
  (when (and (not (etaf-web--ctx-in-card ctx))
             (etaf-web--node-p node)
             (memq (dom-tag node) '(div section ul ol))
             (not (etaf-web--card-grid-class-p node))
             (not (etaf-web--steps-class-p node))
             (not (etaf-web--timeline-class-p node))
             (not (etaf-web--tabs-class-p node)))
    (let* ((raw-elems (cl-remove-if
                       (lambda (n)
                         (and (string-empty-p (etaf-web--clean-text n))
                              (not (etaf-web--find-first
                                    n (lambda (c) (memq (dom-tag c) '(img picture)))))))
                       (etaf-web--element-children node)))
           (heading (when (and raw-elems
                               (memq (dom-tag node) '(div section))
                               (memq (dom-tag (car raw-elems)) '(h2 h3 h4 header)))
                      (car raw-elems)))
           (elems (if heading (cdr raw-elems) raw-elems))
           (tag (and (>= (length elems) 3) (dom-tag (car elems))))
           (entries (and (memq tag '(div article section li))
                         (cl-every (lambda (e) (eq (dom-tag e) tag)) elems)
                         (mapcar (lambda (e) (etaf-web--extract-stream-entry e ctx))
                                 elems))))
      (when (and entries
                 (cl-every #'identity entries)
                 (>= (cl-count-if (lambda (en)
                                    (or (plist-get en :summaries)
                                        (plist-get en :metas)))
                                  entries)
                     2))
        (let* ((hdr-md (and heading (etaf-web--ctx-emit-block heading ctx)))
               (entry-hashes (if (and heading (memq (dom-tag heading) '(h3 h4)))
                                 "####"
                               "###"))
               (body-md (mapconcat (lambda (en)
                                     (etaf-web--format-stream-entry en entry-hashes))
                                   entries "\n\n---\n\n")))
          (if (and hdr-md (not (string-empty-p hdr-md)))
              (concat hdr-md "\n\n" body-md)
            body-md))))))


(provide 'etaf-web-compile-streams)
;;; etaf-web-compile-streams.el ends here
