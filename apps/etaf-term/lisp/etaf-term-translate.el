;;; etaf-term-translate.el --- Optional etaf-translate provider for etaf-term -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Decoupled logical-paragraph content provider for `etaf-translate', owned by
;; `etaf-term'.  Reconstructs wrapped terminal and TUI lines into logical
;; paragraphs, stitches mid-word soft wraps, skips prompts/code/statuslines and
;; clears stale group anchors on in-place scroll.  Registers lazily when
;; `etaf-translate' is loaded so `etaf-term' keeps zero hard dependency on
;; `etaf-translate'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)

(declare-function etaf-translate-register-provider "etaf-translate" (name &rest spec))
(declare-function etaf-translate-provider-tree "etaf-translate" (runtime))
(declare-function etaf-translate-provider-present "etaf-translate" (runtime updates))
(declare-function etaf-translate-provider-clear "etaf-translate" (runtime))
(declare-function etaf-translate-text-meaningful-p "etaf-translate" (text))
(declare-function etaf-translate-text-matches-target-p "etaf-translate" (text target-lang))
(declare-function etaf-translate-make-unit "etaf-translate" (&rest args))
(declare-function etaf-translate-unit-host-id "etaf-translate" (unit))
(declare-function etaf-translate-render-companion "etaf-translate" (runtime unit translated &optional style))
(declare-function etaf-translate-render-override "etaf-translate" (runtime unit translated))

(defvar etaf-term--translate-groups (make-hash-table :test #'eq :weakness 'key)
  "Map from mounted `etaf-term' Runtime to hash table of ANCHOR-ID -> HOST-IDs.")

(defvar etaf-term--translate-painted (make-hash-table :test #'eq :weakness 'key)
  "Map from `etaf-term' Runtime to hash table of ANCHOR-ID -> painted HOST-IDs.")

(defun etaf-term--translate-node-classes (props)
  "Return the list of class name strings declared in PROPS."
  (let ((cls (plist-get props :class)))
    (cond
     ((null cls) nil)
     ((stringp cls) (split-string cls "[ \t]+" t))
     ((symbolp cls) (list (symbol-name cls)))
     ((listp cls)
      (mapcar (lambda (c) (if (symbolp c) (symbol-name c) (format "%s" c))) cls))
     (t nil))))

(defun etaf-term--translate-node-text (node)
  "Return concatenated plain text beneath Host NODE."
  (if (eq (plist-get node :tag) 'text)
      (or (plist-get node :text) "")
    (mapconcat #'etaf-term--translate-node-text
               (plist-get node :children) "")))

(defun etaf-term--translate-surface-p (node)
  "Return non-nil when Host NODE is an `etaf-term' surface container."
  (and (eq (plist-get node :tag) 'column)
       (member "etaf-term-surface"
               (etaf-term--translate-node-classes (plist-get node :props)))))

(defun etaf-term--translate-collect-surfaces (host-tree)
  "Return list of `.etaf-term-surface' Host nodes in HOST-TREE."
  (let ((out nil))
    (cl-labels
        ((walk (nodes)
           (dolist (n nodes)
             (if (etaf-term--translate-surface-p n)
                 (push n out)
               (walk (plist-get n :children))))))
      (walk host-tree))
    (nreverse out)))

(defun etaf-term--translate-match-p (runtime _buffer)
  "Return non-nil when RUNTIME contains a mounted `.etaf-term-surface'."
  (and runtime
       (etaf-runtime-mounted-p runtime)
       (not (null (etaf-term--translate-collect-surfaces
                   (etaf-translate-provider-tree runtime))))))

(defun etaf-term--translate-surface-cols (surface rows)
  "Return nominal column width of terminal SURFACE from its `:width' or ROWS."
  (let* ((w (plist-get (plist-get surface :props) :width))
         (explicit (and (consp w) (eq (car w) 'ch) (numberp (cadr w)) (cadr w)))
         (max-w (cl-loop for r in rows maximize (string-width (plist-get r :raw))
                         into m finally return (or m 0))))
    (max 24 (or explicit 0) max-w)))

(defun etaf-term--translate-collect-rows (surface)
  "Collect terminal row `box' plists under SURFACE in top-to-bottom order."
  (let ((rows nil))
    (dolist (child (plist-get surface :children))
      (when (eq (plist-get child :tag) 'box)
        (let* ((props (plist-get child :props))
               (classes (etaf-term--translate-node-classes props))
               (raw (etaf-term--translate-node-text child)))
          (push (list :id (plist-get child :id)
                      :raw raw
                      :geo (plist-get child :geometry)
                      :no-translate (eq (plist-get props :translate) 'no)
                      :wrap-cont (and (member "etaf-term-wrap-cont" classes) t)
                      :children (plist-get child :children))
                rows))))
    (nreverse rows)))

(defun etaf-term--translate-detect-gutter (rows)
  "Detect uniform editor line-number gutter width across ROWS, or nil.
Matches Vim/Neovim `:set number' gutters such as `  14 ' when at least 3
non-blank rows (and >= 40%) begin with line numbers."
  (let ((nonblank 0)
        (numbered 0)
        (widths nil))
    (dolist (r rows)
      (unless (plist-get r :no-translate)
        (let ((raw (plist-get r :raw)))
          (unless (string-blank-p raw)
            (cl-incf nonblank)
            (when (string-match "\\`\\([ \t]*[0-9]+[ \t]*[│▏▎▕]?[ \t]+\\)" raw)
              (cl-incf numbered)
              (push (length (match-string 1 raw)) widths))))))
    (when (and (>= numbered 3)
               (> nonblank 0)
               (>= (/ (float numbered) nonblank) 0.4))
      (apply #'min widths))))

(defun etaf-term--translate-strip-gutter (raw gutter-w)
  "Strip editor line-number gutter of width GUTTER-W from RAW.
Return `(NUMBERED-P . BODY)'."
  (cond
   ((null gutter-w) (cons nil raw))
   ((string-match "\\`\\([ \t]*[0-9]+[ \t]*[│▏▎▕]?[ \t]+\\)" raw)
    (cons t (substring raw (match-end 1))))
   ((and (>= (length raw) gutter-w)
         (string-match-p "\\`[ \t│▏▎▕]+\\'" (substring raw 0 gutter-w)))
    (cons nil (substring raw gutter-w)))
   (t (cons nil raw))))

(defun etaf-term--translate-skip-line-p (trimmed raw)
  "Return non-nil when terminal line TRIMMED / RAW is UI chrome or non-prose."
  (or (string-blank-p trimmed)
      ;; Vim empty-buffer tildes / overflow markers.
      (string-match-p "\\`[~@]+\\'" trimmed)
      ;; HTML comments (e.g. <!-- BEGIN:GENERATED -->).
      (string-match-p "\\`<!--.*-->\\'" trimmed)
      ;; Horizontal rules, Markdown pipe-table dividers & box-drawing borders.
      (string-match-p "\\`[-=_─━═+|┌┐└┘├┤┬┴┼*#]\\{3,\\}\\'" trimmed)
      (and (string-match-p "\\`|[ \t:|-]+|\\'" trimmed)
           (string-match-p "---" trimmed))
      ;; Vim / Neovim / tmux statuslines and file-info lines.
      (string-match-p
       "\\`\\(?:NORMAL\\|INSERT\\|VISUAL\\|V-LINE\\|V-BLOCK\\|REPLACE\\|COMMAND\\|TERMINAL\\)\\b"
       trimmed)
      (string-match-p "\\`-- \\(?:INSERT\\|REPLACE\\|VISUAL\\)" trimmed)
      (string-match-p "\\`\"[^\"]+\" [0-9]+\\(?:L\\| lines\\), [0-9]+\\(?:B\\| bytes\\)" trimmed)
      (string-match-p "\\bbuffers\\s-*\\'" trimmed)
      ;; `ls -l' and `git status -sb' tabular rows.
      (string-match-p "\\`[-dlcbps][rwxstST-]\\{9\\}[@.+]?\\s-+[0-9]+\\s-+" trimmed)
      (string-match-p "\\`\\(?:[MADRCU?!]\\|\\?\\?\\)[ \t]+[^ \t]+\\'" trimmed)
      ;; Raw Elisp / code declarations & diff headers.
      (string-match-p "\\`\\(?:diff --git \\|index [0-9a-f]+\\.\\.[0-9a-f]+\\|@@ [-+0-9, ]+ @@\\)" trimmed)
      (string-match-p "\\`(\\(?:defun\\|defmacro\\|defvar\\|defcustom\\|defconst\\|require\\|provide\\|add-to-list\\|setq\\|let\\*?\\|use-package\\|package-\\|call-interactively\\)\\b" trimmed)
      (string-match-p "\\`;+\\s-*\\(?:-\\*-\\|SPDX-\\)" trimmed)
      ;; Pure indented code line (4+ spaces) containing code punctuation.
      (and (string-match-p "\\`    " raw)
           (string-match-p "[{}();=<>]" trimmed))))

(defun etaf-term--translate-standalone-line-p (trimmed)
  "Return non-nil when TRIMMED is a standalone image/badge link line."
  (or (string-match-p "\\`!\\[[^]]*\\]([^)]*)\\s-*\\'" trimmed)
      (string-match-p "\\`\\[!?\\[[^]]*\\]([^)]*)\\]([^)]*)\\s-*\\'" trimmed)
      (string-match-p "\\`\\[[^]]+\\]([^)]+)\\s-*\\'" trimmed)))

(defun etaf-term--translate-heading-p (trimmed)
  "Return non-nil when TRIMMED starts a Markdown ATX heading."
  (string-match-p "\\`#{1,6}[ \t]+\\S-" trimmed))

(defun etaf-term--translate-list-item-p (trimmed)
  "Return non-nil when TRIMMED starts a bullet or numbered list item."
  (string-match-p "\\`\\(?:[-*+•][ \t]+\\|[0-9]+[.)][ \t]+\\)" trimmed))

(defun etaf-term--translate-quote-p (trimmed)
  "Return non-nil when TRIMMED starts a blockquote line."
  (string-match-p "\\`>[ \t]?" trimmed))

(defun etaf-term--translate-table-row-p (trimmed)
  "Return non-nil when TRIMMED begins a Markdown pipe-table row."
  (and (string-prefix-p "|" trimmed)
       (> (length trimmed) 2)))

(defun etaf-term--translate-join-rows (entries)
  "Join terminal row ENTRIES into one logical paragraph string.
Each entry is `(BODY FULL-WIDTH-P WRAP-CONT-P)'.  When a row reaches the full
terminal column width without a trailing space (e.g. Vim soft-wrapping a word
or URL right at the right edge), join directly with no inserted space so split
words like `[ETA' + `F]' or `highligh' + `ted' are reconstructed intact."
  (let ((out "")
        (prev-full nil)
        (prev-trail-space nil))
    (dolist (entry entries)
      (let* ((body (nth 0 entry))
             (full-p (nth 1 entry))
             (lead-space (string-match-p "\\`[ \t]" body))
             (trail-space (string-match-p "[ \t]\\'" body))
             (s (string-trim body)))
        (unless (string-empty-p s)
          (cond
           ((string-empty-p out)
            (setq out s))
           ((and prev-full
                 (not prev-trail-space)
                 (not lead-space)
                 (not (string-match-p "[,;]\\'" out)))
            ;; Exact column-edge mid-word / mid-URL soft wrap: stitch directly.
            (setq out (concat out s)))
           (t
            (let* ((last-ch (aref out (1- (length out))))
                   (first-ch (aref s 0))
                   (cjk-join (and (> last-ch 127) (> first-ch 127))))
              (setq out (concat out (if cjk-join "" " ") s))))))
        (setq prev-full full-p
              prev-trail-space trail-space)))
    out))

(defun etaf-term--translate-extract-surface (surface target-lang groups)
  "Extract logical paragraph units from one `.etaf-term-surface' node."
  (let* ((rows (etaf-term--translate-collect-rows surface))
         (cols (etaf-term--translate-surface-cols surface rows))
         (gutter-w (etaf-term--translate-detect-gutter rows))
         (eff-cols (max 20 (- cols (or gutter-w 0))))
         (in-fence nil)
         (cur-kind nil)
         (cur-entries nil)
         (cur-ids nil)
         (cur-geo nil)
         (prev-short-end nil)
         (units nil))
    (cl-labels
        ((flush ()
           (when (and cur-entries cur-ids)
             (let* ((ordered-ids (nreverse cur-ids))
                    (anchor-id (car (last ordered-ids)))
                    (joined (etaf-term--translate-join-rows (nreverse cur-entries))))
               (when (and (etaf-translate-text-meaningful-p joined)
                          (not (etaf-translate-text-matches-target-p joined target-lang)))
                 (puthash anchor-id ordered-ids groups)
                 (push (etaf-translate-make-unit
                        :id anchor-id
                        :text joined
                        :kind (or cur-kind 'paragraph)
                        :geometry cur-geo)
                       units))))
           (setq cur-kind nil cur-entries nil cur-ids nil cur-geo nil prev-short-end nil)))
      (dolist (row rows)
        (let* ((hid (plist-get row :id))
               (raw (plist-get row :raw))
               (geo (plist-get row :geo))
               (no-tr (plist-get row :no-translate))
               (wrap-cont (plist-get row :wrap-cont))
               (raw-w (string-width raw))
               (full-p (>= raw-w cols))
               (stripped (etaf-term--translate-strip-gutter raw gutter-w))
               (numbered-p (car stripped))
               (body (cdr stripped))
               (trimmed (string-trim body)))
          (cond
           (no-tr (flush))
           ((string-match-p "\\`[ \t]*\\(?:```\\|~~~\\)" body)
            (flush)
            (setq in-fence (not in-fence)))
           (in-fence nil)
           ((etaf-term--translate-skip-line-p trimmed body)
            (flush))
           ((etaf-term--translate-heading-p trimmed)
            (flush)
            (setq cur-kind 'heading cur-geo geo)
            (push (list body full-p wrap-cont) cur-entries)
            (push hid cur-ids)
            (unless full-p (flush)))
           ((etaf-term--translate-standalone-line-p trimmed)
            (flush)
            (setq cur-kind 'paragraph cur-geo geo)
            (push (list body full-p wrap-cont) cur-entries)
            (push hid cur-ids)
            (unless full-p (flush)))
           ((etaf-term--translate-quote-p trimmed)
            (unless (eq cur-kind 'quote-paragraph)
              (flush))
            (let ((qbody (replace-regexp-in-string "\\`[ \t]*>[ \t]?" "" body)))
              (if (string-blank-p qbody)
                  (flush)
                (setq cur-kind 'quote-paragraph cur-geo geo)
                (push (list qbody full-p wrap-cont) cur-entries)
                (push hid cur-ids)
                (setq prev-short-end nil))))
           ((etaf-term--translate-table-row-p trimmed)
            (flush)
            (setq cur-kind 'paragraph cur-geo geo)
            (push (list body full-p wrap-cont) cur-entries)
            (push hid cur-ids)
            (setq prev-short-end (not full-p)))
           ((etaf-term--translate-list-item-p trimmed)
            (flush)
            (setq cur-kind 'paragraph cur-geo geo)
            (push (list body full-p wrap-cont) cur-entries)
            (push hid cur-ids)
            (setq prev-short-end
                  (and (not full-p)
                       (< (string-width trimmed) (* 0.72 eff-cols))
                       (string-match-p "[.!?。！？:]\\'" trimmed))))
           (t
            ;; Plain prose or wrapped continuation line.
            (let ((soft-cont (or wrap-cont (and gutter-w (not numbered-p)))))
              (when (and cur-entries
                         (not soft-cont)
                         (or (eq cur-kind 'quote-paragraph)
                             (and (eq cur-kind 'heading) numbered-p)
                             (and prev-short-end (or numbered-p (null gutter-w)))))
                (flush)))
            (unless cur-kind
              (setq cur-kind 'paragraph))
            (setq cur-geo geo)
            (push (list body full-p wrap-cont) cur-entries)
            (push hid cur-ids)
            (setq prev-short-end
                  (and (not full-p)
                       (< (string-width trimmed) (* 0.72 eff-cols))
                       (string-match-p "[.!?。！？:]\\'" trimmed)))))))
      (flush))
    (nreverse units)))

(defun etaf-term--translate-extract (runtime policy)
  "Extract logical paragraphs from mounted `etaf-term' surfaces in RUNTIME."
  (let* ((tree (etaf-translate-provider-tree runtime))
         (target-lang (plist-get policy :target-lang))
         (surfaces (etaf-term--translate-collect-surfaces tree))
         (groups (make-hash-table :test #'eql))
         (units nil))
    (puthash runtime groups etaf-term--translate-groups)
    (dolist (surface surfaces)
      (setq units (nconc units
                         (etaf-term--translate-extract-surface
                          surface target-lang groups))))
    units))

(defun etaf-term--translate-apply (runtime unit translated mode style)
  "Attach TRANSLATED logical paragraph cleanly to `etaf-term' UNIT in RUNTIME."
  (let* ((hid (etaf-translate-unit-host-id unit))
         (groups (gethash runtime etaf-term--translate-groups))
         (members (or (and groups (gethash hid groups)) (list hid)))
         (earlier (butlast members))
         (painted (or (gethash runtime etaf-term--translate-painted)
                      (let ((tbl (make-hash-table :test #'eql)))
                        (puthash runtime tbl etaf-term--translate-painted)
                        tbl)))
         (prev-members (gethash hid painted))
         (updates nil))
    ;; Clear any previously hidden member rows that no longer belong to this group.
    (dolist (old-id prev-members)
      (unless (memq old-id members)
        (push (cons old-id nil) updates)))
    (let ((view (if (eq mode 'replace)
                    (etaf-translate-render-override runtime unit translated)
                  (etaf-translate-render-companion runtime unit translated style))))
      (if (null view)
          (progn
            (remhash hid painted)
            (dolist (mid members) (push (cons mid nil) updates)))
        (puthash hid members painted)
        (if (eq mode 'replace)
            (progn
              (dolist (mid earlier)
                (push (cons mid (list :mode 'override
                                      :view (etaf-node 'fragment nil nil)))
                      updates))
              (push (cons hid (list :mode 'override :view view)) updates))
          (dolist (mid earlier) (push (cons mid nil) updates))
          (push (cons hid (list :mode 'companion-after :view view)) updates))))
    (etaf-translate-provider-present runtime (nreverse updates))))

(defun etaf-term--translate-clear-ids (runtime ids)
  "Clear stale presentations for anchor IDS and any grouped member rows."
  (let ((painted (gethash runtime etaf-term--translate-painted))
        (seen (make-hash-table :test #'eql))
        (updates nil))
    (dolist (hid ids)
      (let ((members (or (and painted (gethash hid painted)) (list hid))))
        (when painted (remhash hid painted))
        (dolist (mid members)
          (unless (gethash mid seen)
            (puthash mid t seen)
            (push (cons mid nil) updates)))))
    (when updates
      (etaf-translate-provider-present runtime (nreverse updates)))))

(defun etaf-term--translate-clear (runtime)
  "Restore `etaf-term' rows by clearing `etaf-translate' presentations."
  (remhash runtime etaf-term--translate-groups)
  (remhash runtime etaf-term--translate-painted)
  (etaf-translate-provider-clear runtime))

(with-eval-after-load 'etaf-translate
  (when (fboundp 'etaf-translate-register-provider)
    (etaf-translate-register-provider
     'etaf-term
     :match #'etaf-term--translate-match-p
     :extract #'etaf-term--translate-extract
     :apply #'etaf-term--translate-apply
     :clear-ids #'etaf-term--translate-clear-ids
     :clear #'etaf-term--translate-clear)))

(provide 'etaf-term-translate)
;;; etaf-term-translate.el ends here
