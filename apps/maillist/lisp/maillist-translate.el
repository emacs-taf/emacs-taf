;;; maillist-translate.el --- Optional etaf-translate provider for maillist -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Decoupled logical-paragraph content provider, buffer rule and site resolver
;; for `etaf-translate', owned by `maillist'.  Joins 72-column wrapped
;; plain-text email prose and quoted paragraphs while skipping sidebars, diffs
;; and signatures.  Registers lazily when `etaf-translate' is loaded so
;; `maillist' keeps zero hard dependency on `etaf-translate'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)

(declare-function etaf-translate-register-provider "etaf-translate" (name &rest spec))
(declare-function etaf-translate-register-rule "etaf-translate" (name &rest spec))
(declare-function etaf-translate-register-site-resolver "etaf-translate" (fn))
(declare-function etaf-translate-rules "etaf-translate" ())
(declare-function etaf-translate-provider-tree "etaf-translate" (runtime))
(declare-function etaf-translate-provider-present "etaf-translate" (runtime updates))
(declare-function etaf-translate-provider-clear "etaf-translate" (runtime))
(declare-function etaf-translate-text-meaningful-p "etaf-translate" (text))
(declare-function etaf-translate-text-matches-target-p "etaf-translate" (text target-lang))
(declare-function etaf-translate-make-unit "etaf-translate" (&rest args))
(declare-function etaf-translate-unit-host-id "etaf-translate" (unit))
(declare-function etaf-translate-unit-kind "etaf-translate" (unit))
(declare-function etaf-translate-render-companion "etaf-translate" (runtime unit translated &optional style))
(declare-function etaf-translate-render-override "etaf-translate" (runtime unit translated))

(defvar maillist--translate-groups (make-hash-table :test #'eq :weakness 'key)
  "Map from mounted `maillist' Runtime to hash table of ANCHOR-ID -> HOST-IDs.")

(defun maillist--translate-resolve-site (_runtime buffer)
  "Resolve site identifier for a `maillist' BUFFER."
  (when (and (buffer-live-p buffer)
             (string-match-p "\\`\\*[Mm]aillist" (buffer-name buffer)))
    "maillist"))

(defun maillist--translate-node-text (node)
  "Return concatenated plain text beneath Host NODE."
  (if (eq (plist-get node :tag) 'text)
      (or (plist-get node :text) "")
    (mapconcat #'maillist--translate-node-text
               (plist-get node :children) "")))

(defun maillist--translate-join-lines (texts)
  "Join pre-wrapped visual lines TEXTS cleanly into one logical paragraph."
  (let ((out ""))
    (dolist (raw texts)
      (let ((s (string-trim raw)))
        (unless (string-empty-p s)
          (cond
           ((string-empty-p out) (setq out s))
           ((and (string-suffix-p "-" out)
                 (> (length out) 1)
                 (string-match-p "\\`[a-z]" s))
            (setq out (concat (substring out 0 -1) s)))
           (t
            (let* ((last-ch (aref out (1- (length out))))
                   (first-ch (aref s 0))
                   (cjk-join (and (> last-ch 127) (> first-ch 127))))
              (setq out (concat out (if cjk-join "" " ") s))))))))
    out))

(defun maillist--translate-region-reader-p (node)
  "Return non-nil when Host NODE is the `maillist' reader root region."
  (let* ((props (plist-get node :props))
         (region (plist-get props :region)))
    (and (listp region)
         (eq (plist-get region :id) 'reader))))

(defun maillist--translate-body-scroll-p (node)
  "Return non-nil when Host NODE is the `maillist' scrolling email body column."
  (let ((props (plist-get node :props)))
    (and (eq (plist-get props :overflow) 'scroll)
         (equal (plist-get props :aria-label) "邮件正文"))))

(defun maillist--translate-find-node (nodes pred)
  "Depth-first search NODES for first Host matching PRED."
  (cl-loop for node in nodes
           for hit = (if (funcall pred node)
                         node
                       (maillist--translate-find-node
                        (plist-get node :children) pred))
           when hit return hit))

(defun maillist--translate-match-p (runtime buffer)
  "Return non-nil when RUNTIME in BUFFER is a mounted `maillist' reader."
  (and runtime
       (etaf-runtime-mounted-p runtime)
       (buffer-live-p buffer)
       (string-match-p "\\`\\*[Mm]aillist" (buffer-name buffer))
       (not (null (maillist--translate-find-node
                   (etaf-translate-provider-tree runtime)
                   #'maillist--translate-body-scroll-p)))))

(defun maillist--translate-quote-info (text)
  "Return `(DEPTH . BODY)' for quoted email line TEXT, or nil if not quoted."
  (when (string-match "\\`\\(\\(?:[ \t]*>\\)+\\)[ \t]?\\(.*\\)\\'" text)
    (let* ((prefix (match-string 1 text))
           (body (string-trim (match-string 2 text)))
           (depth (cl-count ?> prefix)))
      (cons depth body))))

(defun maillist--translate-skip-line-p (raw)
  "Return non-nil when plain-text email line RAW is non-prose technical noise."
  (let ((trimmed (string-trim raw)))
    (or (string-empty-p trimmed)
        ;; Indented code / patch blocks (4+ leading spaces or tab).
        (string-match-p "\\`\\(?:    \\|\t\\)" raw)
        ;; Unified diff & git patch markers.
        (string-match-p
         "\\`\\(?:diff --git \\|--- \\|\\+\\+\\+ \\|@@ \\|index [0-9a-f]\\{6,\\}\\.\\|From [0-9a-f]\\{20,\\} \\)"
         trimmed)
        ;; Mail headers quoted inline.
        (string-match-p
         "\\`\\(?:From\\|To\\|Cc\\|Bcc\\|Date\\|Subject\\|Message-ID\\|In-Reply-To\\|References\\):[ \t]"
         trimmed)
        ;; Bare URL or angle-bracketed URL line.
        (string-match-p "\\`<?https?://[^ \t]+>?\\'" trimmed)
        ;; Horizontal ASCII divider rules.
        (string-match-p "\\`[-=_*~#]\\{4,\\}\\'" trimmed)
        ;; Pure email quote attribution lines ("On Sun, ..., Alice wrote:").
        (and (< (length trimmed) 140)
             (string-match-p "\\b\\(?:wrote\\|writes\\|said\\):\\s-*\\'" trimmed)))))

(defun maillist--translate-signature-start-p (raw)
  "Return non-nil when email line RAW begins a standard signature block."
  (or (string= raw "-- ")
      (string= (string-trim raw) "--")))

(defun maillist--translate-list-item-p (trimmed)
  "Return non-nil when TRIMMED starts a bullet or numbered list item."
  (string-match-p "\\`\\(?:[-*+•] \\|[0-9]+[.)] \\|([0-9]+) \\)" trimmed))

(defun maillist--translate-body-lines-column-p (node)
  "Return non-nil when NODE is a `maillist-message' body lines container."
  (and (eq (plist-get node :tag) 'column)
       (let ((children (plist-get node :children)))
         (and children
              (cl-some (lambda (ch) (eq (plist-get ch :tag) 'column))
                       children)))
       (equal (plist-get (plist-get node :props) :padding-left) '(ch 3))))

(defun maillist--translate-classify-line (line-col)
  "Classify one `maillist-body-line' column Host LINE-COL.
Returns a plist `(:id ID :geo GEO :type TYPE :depth D :text STR :raw RAW)'
where TYPE is `blank', `skip', `quote' or `prose'."
  (let* ((hid (plist-get line-col :id))
         (geo (plist-get line-col :geometry))
         (child (car (plist-get line-col :children)))
         (cprops (and child (plist-get child :props)))
         (ctag (and child (plist-get child :tag)))
         (role (and cprops (plist-get cprops :role)))
         (raw (or (maillist--translate-node-text line-col) ""))
         (trimmed (string-trim raw)))
    (cond
     ((or (null child) (string-empty-p trimmed))
      (list :id hid :geo geo :type 'blank :raw raw :text ""))
     ;; Interactive rows (quote-fold buttons, links) are UI controls.
     ((eq role 'button)
      (list :id hid :geo geo :type 'skip :raw raw :text trimmed))
     ;; Quote line: box with border-left and quote background.
     ((and (eq ctag 'box) (plist-get cprops :border-left))
      (let ((qinfo (maillist--translate-quote-info raw)))
        (if (or (null qinfo) (string-empty-p (cdr qinfo)))
            (list :id hid :geo geo :type 'quote-blank :depth (or (car qinfo) 1)
                  :raw raw :text "")
          (list :id hid :geo geo :type 'quote :depth (car qinfo)
                :raw raw :text (cdr qinfo)))))
     ;; Patch add/del lines carry a diff background color.
     ((and (eq ctag 'flex) (plist-get cprops :background-color))
      (list :id hid :geo geo :type 'skip :raw raw :text trimmed))
     ;; Standard prose/text line.
     (t
      (list :id hid :geo geo :type 'prose :raw raw :text trimmed)))))

(defun maillist--translate-attribution-p (text)
  "Return non-nil when joined paragraph TEXT is a pure quote attribution line."
  (let ((s (string-trim text)))
    (and (< (length s) 220)
         (or (string-match-p
              "\\`On [^\n]+\\b\\(?:wrote\\|writes\\|said\\):\\s-*\\'" s)
             (string-match-p
              "<[^ \t>]+@[^ \t>]+>\\s-*\\(?:wrote\\|writes\\|said\\)?:?\\s-*\\'" s)))))

(defun maillist--translate-extract-message-body (body-col target-lang groups)
  "Extract logical prose and quote paragraph units from BODY-COL.
Populates GROUPS map (`ANCHOR-ID -> MEMBER-HOST-IDS') and returns unit list."
  (let ((cur-type nil)
        (cur-depth nil)
        (cur-texts nil)
        (cur-ids nil)
        (cur-geo nil)
        (in-sig nil)
        (units nil))
    (cl-labels
        ((flush ()
           (when (and cur-texts cur-ids)
             (let* ((ordered-ids (nreverse cur-ids))
                    (anchor-id (car (last ordered-ids)))
                    (joined (maillist--translate-join-lines (nreverse cur-texts)))
                    (kind (if (eq cur-type 'quote) 'quote-paragraph 'paragraph)))
               (when (and (etaf-translate-text-meaningful-p joined)
                          (not (maillist--translate-attribution-p joined))
                          (not (etaf-translate-text-matches-target-p joined target-lang)))
                 (puthash anchor-id ordered-ids groups)
                 (push (etaf-translate-make-unit
                        :id anchor-id
                        :text joined
                        :kind kind
                        :geometry cur-geo)
                       units))))
           (setq cur-type nil cur-depth nil cur-texts nil cur-ids nil cur-geo nil)))
      (dolist (child (plist-get body-col :children))
        (when (and (not in-sig) (eq (plist-get child :tag) 'column))
          (let* ((info (maillist--translate-classify-line child))
                 (ltype (plist-get info :type))
                 (raw (plist-get info :raw))
                 (text (plist-get info :text))
                 (hid (plist-get info :id))
                 (geo (plist-get info :geo))
                 (depth (plist-get info :depth)))
            (cond
             ((eq ltype 'blank)
              (flush))
             ((eq ltype 'quote-blank)
              (flush))
             ((eq ltype 'skip)
              (flush))
             ((eq ltype 'quote)
              (unless (and (eq cur-type 'quote) (eql cur-depth depth))
                (flush))
              (if (maillist--translate-skip-line-p text)
                  (flush)
                (when (and cur-texts (maillist--translate-list-item-p text))
                  (flush))
                (setq cur-type 'quote cur-depth depth cur-geo geo)
                (push text cur-texts)
                (push hid cur-ids)))
             ((eq ltype 'prose)
              (cond
               ((maillist--translate-signature-start-p raw)
                (flush)
                (setq in-sig t))
               ((maillist--translate-skip-line-p raw)
                (flush))
               (t
                (unless (eq cur-type 'prose)
                  (flush))
                (when (and cur-texts (maillist--translate-list-item-p text))
                  (flush))
                (setq cur-type 'prose cur-depth nil cur-geo geo)
                (push text cur-texts)
                (push hid cur-ids))))))))
      (flush))
    (nreverse units)))

(defun maillist--translate-extract (runtime policy)
  "Extract thread heading and logical email paragraphs from `maillist' RUNTIME."
  (let* ((tree (etaf-translate-provider-tree runtime))
         (target-lang (plist-get policy :target-lang))
         (reader (or (maillist--translate-find-node
                      tree #'maillist--translate-region-reader-p)
                     (maillist--translate-find-node
                      tree #'maillist--translate-body-scroll-p)))
         (scroll-body (and reader
                           (maillist--translate-find-node
                            (list reader) #'maillist--translate-body-scroll-p)))
         (groups (make-hash-table :test #'eql))
         (units nil))
    (puthash runtime groups maillist--translate-groups)
    ;; 1. Thread subject heading (clean subtitle without noisy bar).
    (when reader
      (when-let* ((hdr-node
                   (maillist--translate-find-node
                    (list reader)
                    (lambda (n)
                      (let ((cls (plist-get (plist-get n :props) :class)))
                        (and (eq (plist-get n :tag) 'box)
                             (stringp cls)
                             (string-search "heading" cls)))))))
        (let ((subj (string-trim (maillist--translate-node-text hdr-node))))
          (when (and (etaf-translate-text-meaningful-p subj)
                     (not (etaf-translate-text-matches-target-p subj target-lang)))
            (push (etaf-translate-make-unit
                   :id (plist-get hdr-node :id)
                   :text subj
                   :kind 'heading
                   :geometry (plist-get hdr-node :geometry))
                  units)))))
    ;; 2. Walk every message body container inside the scrolling reader column.
    (when scroll-body
      (cl-labels
          ((collect-bodies (nodes)
             (dolist (n nodes)
               (if (maillist--translate-body-lines-column-p n)
                   (setq units (nconc units
                                      (maillist--translate-extract-message-body
                                       n target-lang groups)))
                 (collect-bodies (plist-get n :children))))))
        (collect-bodies (plist-get scroll-body :children))))
    units))

(defun maillist--translate-apply (runtime unit translated mode style)
  "Apply TRANSLATED paragraph cleanly to `maillist' UNIT in RUNTIME."
  (let* ((hid (etaf-translate-unit-host-id unit))
         (kind (etaf-translate-unit-kind unit))
         (groups (gethash runtime maillist--translate-groups))
         (members (and groups (gethash hid groups)))
         (earlier (and members (butlast members)))
         (updates nil))
    (pcase mode
      ('replace
       ;; Replace mode hides wrapped prefix lines and renders the complete
       ;; translated paragraph once on the anchor with hover-original tooltip.
       (if-let* ((view (etaf-translate-render-override runtime unit translated)))
           (progn
             (dolist (mid earlier)
               (push (cons mid (list :mode 'override
                                     :view (etaf-node 'fragment nil nil)))
                     updates))
             (push (cons hid (list :mode 'override :view view)) updates))
         (dolist (mid earlier) (push (cons mid nil) updates))
         (push (cons hid nil) updates)))
      (_
       ;; Bilingual mode keeps all wrapped original lines intact and attaches
       ;; ONE complete translated paragraph cleanly below the anchor line.
       (dolist (mid earlier) (push (cons mid nil) updates))
       (let ((view (etaf-translate-render-companion runtime unit translated style)))
         (push (cons hid (when view
                           (list :mode (if (eq kind 'heading)
                                           'companion-inside
                                         'companion-after)
                                 :view view)))
               updates))))
    (etaf-translate-provider-present runtime (nreverse updates))))

(defun maillist--translate-clear (runtime)
  "Restore `maillist' lines by clearing `etaf-translate' presentations."
  (remhash runtime maillist--translate-groups)
  (etaf-translate-provider-clear runtime))

(with-eval-after-load 'etaf-translate
  (when (fboundp 'etaf-translate-register-site-resolver)
    (etaf-translate-register-site-resolver #'maillist--translate-resolve-site))
  (when (and (fboundp 'etaf-translate-register-rule)
             (fboundp 'etaf-translate-rules)
             (not (assq 'maillist-translate-default (etaf-translate-rules))))
    (etaf-translate-register-rule
     'maillist-translate-default
     :priority 90
     :buffer-regexp "\\`\\*[Mm]aillist"
     :exclude-roles '(navigation toolbar statusbar)))
  (when (fboundp 'etaf-translate-register-provider)
    (etaf-translate-register-provider
     'maillist
     :match #'maillist--translate-match-p
     :extract #'maillist--translate-extract
     :apply #'maillist--translate-apply
     :clear #'maillist--translate-clear)))

(provide 'maillist-translate)
;;; maillist-translate.el ends here
