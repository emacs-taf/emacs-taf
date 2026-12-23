;;; etaf-md-splice.el --- Incremental splice parsing and block reconciliation -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Block digesting, asset attachment, two-pass slot reconciliation, and O(Δ)
;; incremental splice parsing for `etaf-md'.  Records `:render-begin' on each
;; entry so shifted blocks keep zero-repaint performance while preserving O(1)
;; `:source-span' accuracy.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc)
(require 'etaf-md-cache)
(require 'etaf-md-parse)

(declare-function etaf-md--block-state-prune "etaf-md-env" (session slot))
(declare-function etaf-md--env "etaf-md-model" (session))
(declare-function etaf-md--read "etaf-md-model" (session key))
(declare-function etaf-md--page-widths "etaf-md-views" (session width))
(declare-function etaf-md--figure-block-p "etaf-md-views" (block))
(declare-function etaf-md--block-view "etaf-md-views" (session slot ref cell block trailing widths))
(declare-function etaf-md-typeset-attach "etaf-md-typeset" (block env))
(declare-function etaf-md-typeset-available-p "etaf-md-typeset" ())
(declare-function etaf-md--typeset-block-kind "etaf-md-typeset" (block))
(declare-function etaf-md-qrcode-attach "etaf-md-qrcode" (block))
(declare-function etaf-md-assets-attach "etaf-md-assets" (block session))

(defconst etaf-md--block-ref-prefix "etaf-md-block-"
  "Prefix of the symbol naming a block's box for point-to-block lookup.")

(defvar etaf-md--slot-counter 0
  "Monotonic counter naming stable block slot symbols.")

(defconst etaf-md--reparse-neighbours 1
  "Unchanged blocks parsed again on each side of an edit.")

(defun etaf-md--make-slot ()
  "Return a unique opaque symbol identifying a stable block slot."
  (make-symbol (format "etaf-md-slot-%d" (cl-incf etaf-md--slot-counter))))

;;; ---------------------------------------------------------------------------
;;; Block emptiness & source-range stripping
;;; ---------------------------------------------------------------------------

(defun etaf-md--block-source (block text)
  "Return BLOCK's own source slice in TEXT, or nil without a range."
  (let ((begin (plist-get block :begin))
        (end (plist-get block :end)))
    (and (integerp begin) (integerp end) (<= 0 begin end (length text))
         (substring text begin end))))

(defun etaf-md--table-skeleton (block)
  "Return BLOCK's table as the pipe-and-dashes source that defines it."
  (let* ((columns (max 1 (length (or (plist-get block :aligns)
                                     (plist-get block :header)))))
         (cells (number-sequence 1 columns))
         (bar (concat "|" (mapconcat (lambda (_) "     |") cells "")))
         (rule (concat "|" (mapconcat (lambda (_) "-----|") cells ""))))
    (concat bar "\n" rule "\n" bar)))

(defun etaf-md--block-marker (block)
  "Return the source skeleton BLOCK paints when its render has no content."
  (pcase (plist-get block :type)
    ('heading (concat (make-string (max 1 (or (plist-get block :level) 1)) ?#) " "))
    ('list-item (if-let* ((start (plist-get block :start)))
                    (format "%s. " start)
                  "- "))
    ('blockquote "> ")
    ('code-block (let ((info (or (plist-get block :info)
                                 (plist-get block :lang) "")))
                   (if (string-empty-p info) "```" (concat "```" info))))
    ('table (etaf-md--table-skeleton block))
    (_ nil)))

(defun etaf-md--blank-p (value)
  "Return non-nil when VALUE holds no text."
  (string-empty-p (string-trim (or value ""))))

(defun etaf-md--block-content (block text)
  "Return BLOCK's own text in TEXT without its marker and line break."
  (when-let* ((begin (plist-get block :begin))
              (end (plist-get block :end))
              ((integerp begin))
              ((integerp end))
              ((<= 0 begin end (length text))))
    (let* ((slice (substring text begin end))
           (marker (etaf-md--block-marker block)))
      (when (and marker (string-prefix-p marker slice))
        (setq slice (substring slice (length marker))))
      (string-trim slice))))

(defun etaf-md--inline-text (node)
  "Return the text NODE paints across any block/inline shape."
  (cond ((stringp node) node)
        ((null node) "")
        ((and (consp node) (keywordp (car node)))
         (or (plist-get node :text)
             (and (eq (plist-get node :type) 'image)
                  (or (plist-get node :alt) (plist-get node :url) ""))
             (mapconcat #'etaf-md--inline-text (plist-get node :children) "")))
        ((listp node)
         (mapconcat #'etaf-md--inline-text node ""))
        (t "")))

(defun etaf-md--table-blank-p (block)
  "Return non-nil when BLOCK's table holds no cell text."
  (cl-every (lambda (row)
              (cl-every (lambda (cell)
                          (etaf-md--blank-p (etaf-md--inline-text cell)))
                        (if (listp row) row nil)))
            (remq nil (cons (plist-get block :header) (plist-get block :rows)))))

(defun etaf-md--block-empty-p (block &optional text)
  "Return non-nil when BLOCK paints no content, so the page shows its marker."
  (and (etaf-md--block-marker block)
       (pcase (plist-get block :type)
         ('table (etaf-md--table-blank-p block))
         ((or 'heading 'list-item 'blockquote 'code-block)
          (etaf-md--blank-p (etaf-md--inline-text block)))
         (_ (when text
              (etaf-md--blank-p (etaf-md--block-content block text)))))))

(defun etaf-md--rendered-block (node)
  "Return NODE without source offsets/spans recursively for equality checks.
Stripping `:begin', `:end', `:source-span', `:code-line-starts' and
`:attr-spans' keeps unchanged blocks and containers equal across edits above
them so O(Δ) reconciliation never repaints untouched siblings."
  (if (not (and (listp node) (keywordp (car node))))
      node
    (let ((rest node)
          (out nil))
      (while rest
        (let ((k (car rest))
              (v (cadr rest)))
          (unless (memq k '(:begin :end :source-span :code-line-starts :attr-spans))
            (setq out
                  (cons
                   (cond
                    ((memq k '(:children :items :definitions))
                     (mapcar #'etaf-md--rendered-block v))
                    ((eq k :header)
                     (mapcar (lambda (c) (mapcar #'etaf-md--rendered-block c)) v))
                    ((eq k :rows)
                     (mapcar (lambda (r)
                               (mapcar (lambda (c)
                                         (mapcar #'etaf-md--rendered-block c))
                                       r))
                             v))
                    (t v))
                   (cons k out)))))
        (setq rest (cddr rest)))
      (nreverse out))))

(defun etaf-md--front-matter-end (text)
  "Return the offset past TEXT's front matter, or 0 when it has none."
  (if-let* ((split (and (stringp text) (etaf-doc-frontmatter-split text)))
            (bounds (plist-get split :bounds)))
      (cdr bounds)
    0))

(defun etaf-md--count-blank-lines (text begin end &optional trailing-eof)
  "Return the blank-line gap in TEXT between offsets BEGIN and END."
  (let ((total 0)
        (lead 0)
        (cur 0)
        (seen-nonblank nil)
        (pos (max 0 (or begin 0)))
        (limit (min (length text) (max 0 (or end 0)))))
    (while (< pos limit)
      (let* ((nl (string-search "\n" text pos))
             (line-end (if (and nl (< nl limit)) nl limit))
             (blank t)
             (i pos))
        (while (and blank (< i line-end))
          (unless (memq (aref text i) '(?\s ?\t ?\r))
            (setq blank nil))
          (setq i (1+ i)))
        (if blank
            (progn
              (setq total (1+ total)
                    cur (1+ cur))
              (unless seen-nonblank
                (setq lead (1+ lead))))
          (setq seen-nonblank t
                cur 0))
        (setq pos (1+ line-end))))
    (cond
     ((not seen-nonblank) total)
     (trailing-eof lead)
     (t (max lead cur)))))

;;; ---------------------------------------------------------------------------
;;; Assets, digests and entry reconciliation
;;; ---------------------------------------------------------------------------

(defun etaf-md--attach-block-assets (block env &optional session)
  "Attach cached diagram, QR, image and workspace assets onto BLOCK."
  (when (and env (fboundp 'etaf-md-typeset-attach))
    (setq block (etaf-md-typeset-attach block env)))
  (when (fboundp 'etaf-md-qrcode-attach)
    (setq block (etaf-md-qrcode-attach block)))
  (when (and session (fboundp 'etaf-md-assets-attach))
    (setq block (etaf-md-assets-attach block session)))
  (when (fboundp 'etaf-md-cache-warm-block)
    (etaf-md-cache-warm-block block)
    (let* ((urls (etaf-md-cache--extract-block-urls block))
           (paths (and urls (delq nil (mapcar #'etaf-md-cache-image-path urls)))))
      (when paths
        (setq block (plist-put (copy-sequence block) :cached-images paths)))))
  block)

(defun etaf-md--block-digest (block text)
  "Return a content digest string for BLOCK in TEXT."
  (let ((source (or (etaf-md--block-source block text) ""))
        (asset-sig (when-let* ((ad (plist-get block :asset-data)))
                     (let ((print-circle t) (print-length 12) (print-level 4))
                       (prin1-to-string ad)))))
    (concat (or (and (plist-get block :type)
                     (symbol-name (plist-get block :type)))
                "block")
            ":"
            (secure-hash 'sha1
                         (concat source "\0"
                                 (or (plist-get block :picture) "") "\0"
                                 (or (plist-get block :qr) "") "\0"
                                 (or asset-sig "") "\0"
                                 (mapconcat #'identity
                                            (plist-get block :cached-images) "|"))))))

(defun etaf-md--wide-block-p (block)
  "Return non-nil when BLOCK may break out wider than the prose column."
  (and (listp block)
       (or (eq (plist-get block :type) 'table)
           (etaf-md--figure-block-p block))))

(defun etaf-md--make-entry (session block text trailing widths &optional reuse-entry)
  "Build or update a published block entry for BLOCK with TRAILING blank lines.
Records `:render-begin' matching the block offset painted into `:cell' so
shifted unchanged blocks stay zero-repaint and adjust `:source-span' in O(1)."
  (let* ((digest (etaf-md--block-digest block text))
         (figure (and (etaf-md--figure-block-p block) t))
         (wide (and (etaf-md--wide-block-p block) t))
         (cur-begin (plist-get block :begin)))
    (if reuse-entry
        (let* ((slot (plist-get reuse-entry :slot))
               (ref (plist-get reuse-entry :ref))
               (cell (plist-get reuse-entry :cell))
               (old-block (plist-get reuse-entry :block))
               (same-content (and (equal (plist-get reuse-entry :key) digest)
                                  (equal (etaf-md--rendered-block old-block)
                                         (etaf-md--rendered-block block))))
               (same-shell (and (eql (plist-get reuse-entry :trailing) trailing)
                                (eq (plist-get reuse-entry :figure-p) figure)
                                (eq (plist-get reuse-entry :wide-p) wide)))
               (render-begin (if same-content
                                 (or (plist-get reuse-entry :render-begin)
                                     (plist-get old-block :begin))
                               cur-begin))
               (view (if same-shell
                         (plist-get reuse-entry :view)
                       (etaf-md--block-view
                        session slot ref cell block trailing widths))))
          (unless same-content
            (etaf-set-value cell block))
          (when-let* ((states (plist-get session :block-states)))
            (unless (gethash slot states)
              (puthash slot (etaf-ref nil :name 'etaf-md-block-state) states)))
          (list :slot slot :ref ref :cell cell :key digest :block block
                :render-begin render-begin
                :trailing trailing :figure-p figure :wide-p wide :view view))
      (let* ((slot (etaf-md--make-slot))
             (ref (make-symbol etaf-md--block-ref-prefix))
             (cell (etaf-ref block :name 'etaf-md-block-cell))
             (view (etaf-md--block-view
                    session slot ref cell block trailing widths)))
        (when-let* ((states (plist-get session :block-states)))
          (puthash slot (etaf-ref nil :name 'etaf-md-block-state) states))
        (list :slot slot :ref ref :cell cell :key digest :block block
              :render-begin cur-begin
              :trailing trailing :figure-p figure :wide-p wide :view view)))))

(defun etaf-md--preserve-stale-picture (blk reuse)
  "Carry forward previous rendered picture on REUSE during live edits of BLK."
  (if (and reuse
           (bound-and-true-p etaf-md-typeset)
           (fboundp 'etaf-md-typeset-available-p)
           (etaf-md-typeset-available-p)
           (fboundp 'etaf-md--typeset-block-kind)
           (not (plist-get blk :picture)))
      (let* ((old-blk (plist-get reuse :block))
             (old-pic (plist-get old-blk :picture))
             (kind (etaf-md--typeset-block-kind blk))
             (src (plist-get blk :text)))
        (if (and kind
                 (eq kind (etaf-md--typeset-block-kind old-blk))
                 (stringp src)
                 (not (string-blank-p src))
                 (stringp old-pic)
                 (file-exists-p old-pic))
            (plist-put (copy-sequence blk) :picture old-pic)
          blk))
    blk))

(defun etaf-md--reconcile-pass2 (prepared matched used-old old-vec)
  "Assign remaining unmatched OLD-VEC slots to unmatched PREPARED blocks."
  (let ((n-new (length prepared))
        (n-old (length old-vec)))
    (dotimes (i n-new)
      (unless (aref matched i)
        (let ((btype (plist-get (aref prepared i) :type))
              (hit nil))
          (dotimes (j n-old)
            (when (and (null hit) (not (aref used-old j))
                       (eq (plist-get (plist-get (aref old-vec j) :block) :type)
                           btype))
              (setq hit j)))
          (unless hit
            (dotimes (j n-old)
              (when (and (null hit) (not (aref used-old j)))
                (setq hit j))))
          (when hit
            (aset used-old hit t)
            (aset matched i (aref old-vec hit))))))))

(defun etaf-md--reconcile-slice (session old-entries new-blocks next-begin
                                         text widths env &optional has-footnotes)
  "Reconcile NEW-BLOCKS against OLD-ENTRIES in a local slice."
  (let* ((n-new (length new-blocks))
         (n-old (length old-entries))
         (used-old (make-vector n-old nil))
         (matched (make-vector n-new nil))
         (prepared (make-vector n-new nil))
         (trailings (make-vector n-new 0))
         (old-vec (vconcat old-entries))
         (by-digest (make-hash-table :test #'equal)))
    (dotimes (j n-old)
      (let ((k (plist-get (aref old-vec j) :key)))
        (puthash k (nconc (gethash k by-digest) (list j)) by-digest)))
    (let ((rest new-blocks)
          (i 0))
      (while rest
        (let* ((blk (etaf-md--attach-block-assets (car rest) env session))
               (nxt (cadr rest))
               (end (or (plist-get blk :end) (length text)))
               (gap-end (if nxt (or (plist-get nxt :begin) end) next-begin))
               (at-eof (and (null nxt) (>= gap-end (length text))))
               (tr (cond
                    ((and at-eof has-footnotes) 0)
                    ((< end gap-end)
                     (etaf-md--count-blank-lines text end gap-end at-eof))
                    (t 0)))
               (dig (etaf-md--block-digest blk text)))
          (aset prepared i blk)
          (aset trailings i tr)
          (when-let* ((cands (gethash dig by-digest)))
            (let ((hit nil))
              (dolist (j cands)
                (when (and (null hit) (not (aref used-old j))
                           (equal (etaf-md--rendered-block
                                   (plist-get (aref old-vec j) :block))
                                  (etaf-md--rendered-block blk)))
                  (setq hit j)))
              (when hit
                (aset used-old hit t)
                (aset matched i (aref old-vec hit))))))
        (setq rest (cdr rest) i (1+ i))))
    (etaf-md--reconcile-pass2 prepared matched used-old old-vec)
    (dotimes (j n-old)
      (unless (aref used-old j)
        (etaf-md--block-state-prune session (plist-get (aref old-vec j) :slot))))
    (let (out)
      (dotimes (i n-new)
        (let* ((reuse (aref matched i))
               (blk (etaf-md--preserve-stale-picture (aref prepared i) reuse)))
          (push (etaf-md--make-entry session blk text (aref trailings i) widths reuse)
                out)))
      (nreverse out))))

(defun etaf-md--shift-entry (entry new-block)
  "Return a copy of ENTRY with shifted NEW-BLOCK, keeping `:render-begin'."
  (let ((copy (copy-sequence entry)))
    (plist-put copy :block new-block)))

(defun etaf-md--update-prev-boundary (session old-prefix mid-entries suffix-entries
                                              text widths has-footnotes)
  "Update trailing blank lines of the last entry in OLD-PREFIX if changed."
  (when old-prefix
    (let* ((prev-cell (last old-prefix))
           (prev-entry (car prev-cell))
           (prev-block (plist-get prev-entry :block))
           (prev-end (or (plist-get prev-block :end) 0))
           (prev-at-eof (and (null mid-entries) (null suffix-entries)))
           (after-begin (cond
                         (mid-entries
                          (or (plist-get (plist-get (car mid-entries) :block) :begin)
                              prev-end))
                         (suffix-entries
                          (or (plist-get (plist-get (car suffix-entries) :block) :begin)
                              prev-end))
                         (t (length text))))
           (new-tr (cond
                    ((and prev-at-eof has-footnotes) 0)
                    ((< prev-end after-begin)
                     (etaf-md--count-blank-lines text prev-end after-begin prev-at-eof))
                    (t 0))))
      (unless (eql new-tr (plist-get prev-entry :trailing))
        (let* ((slot (plist-get prev-entry :slot))
               (ref (plist-get prev-entry :ref))
               (cell (plist-get prev-entry :cell))
               (updated (copy-sequence prev-entry)))
          (setq updated (plist-put updated :trailing new-tr))
          (setq updated
                (plist-put updated :view
                           (etaf-md--block-view
                            session slot ref cell prev-block new-tr widths)))
          (setcar prev-cell updated))))))

(defun etaf-md--publish-entries (session document text splice-info)
  "Return `(ENTRIES LEADING VIEWS-CHANGED)' for DOCUMENT of SESSION."
  (let* ((blocks (plist-get document :children))
         (old-entries (plist-get session :entries))
         (widths (etaf-md--page-widths session (etaf-md--read session :width)))
         (env (etaf-md--env session))
         (front (etaf-md--front-matter-end text))
         (first-begin (if blocks
                          (or (plist-get (car blocks) :begin) (length text))
                        (length text)))
         (leading (if (< front first-begin)
                      (etaf-md--count-blank-lines text front first-begin)
                    0))
         (has-footnotes (and (plist-get document :footnotes) t))
         (entries
          (if (and splice-info old-entries)
              (let* ((head (plist-get splice-info :head))
                     (tail (plist-get splice-info :tail))
                     (mcount (plist-get splice-info :middle-count))
                     (old-prefix (seq-take old-entries head))
                     (old-mid (cl-subseq old-entries head tail))
                     (old-suffix (nthcdr tail old-entries))
                     (new-mid (cl-subseq blocks head (+ head mcount)))
                     (new-suffix-blocks (nthcdr (+ head mcount) blocks))
                     (next-begin (if new-suffix-blocks
                                     (or (plist-get (car new-suffix-blocks) :begin)
                                         (length text))
                                   (length text)))
                     (mid-entries
                      (etaf-md--reconcile-slice
                       session old-mid new-mid next-begin text widths env
                       (and (null new-suffix-blocks) has-footnotes)))
                     (suffix-entries
                      (cl-mapcar #'etaf-md--shift-entry
                                 old-suffix new-suffix-blocks)))
                (etaf-md--update-prev-boundary
                 session old-prefix mid-entries suffix-entries
                 text widths has-footnotes)
                (nconc old-prefix mid-entries suffix-entries))
            (etaf-md--reconcile-slice
             session (or old-entries nil) blocks (length text) text widths env
             has-footnotes)))
         (views-changed
          (or (not (= (length entries) (length old-entries)))
              (not (cl-every (lambda (a b)
                               (eq (plist-get a :view) (plist-get b :view)))
                             entries old-entries)))))
    (list entries leading views-changed)))

(defun etaf-md--block-ref-table (entries)
  "Return ENTRIES as a table from each entry's box reference to its slot."
  (let ((table (make-hash-table :test #'eq)))
    (dolist (entry entries)
      (when-let* ((ref (plist-get entry :ref)))
        (puthash ref (plist-get entry :slot) table)))
    table))

;;; ---------------------------------------------------------------------------
;;; Incremental splice parser
;;; ---------------------------------------------------------------------------

(defun etaf-md--shared-start (old new)
  "Return how many characters OLD and NEW share from the start."
  (let* ((common (min (length old) (length new)))
         (result (compare-strings old 0 common new 0 common)))
    (if (eq result t) common (1- (abs result)))))

(defun etaf-md--shared-end (old new limit)
  "Return how many characters at the end of OLD and NEW match, up to LIMIT."
  (let ((low 0)
        (high limit))
    (while (< low high)
      (let ((middle (/ (+ low high 1) 2)))
        (if (eq t (compare-strings old (- (length old) middle) nil
                                   new (- (length new) middle) nil))
            (setq low middle)
          (setq high (1- middle)))))
    low))

(defun etaf-md--changed-span (old new)
  "Return `(OLD-START OLD-END NEW-END)' naming what differs between OLD and NEW."
  (let* ((start (etaf-md--shared-start old new))
         (tail (etaf-md--shared-end old new (- (min (length old) (length new)) start))))
    (list start (- (length old) tail) (- (length new) tail))))

(defun etaf-md--region-fence-state (text from to)
  "Scan TEXT between FROM and TO for code fences, containers and doc defs."
  (let ((pos from)
        (fence nil)
        (depth 0)
        (footnote nil)
        (doc-def nil))
    (while (< pos to)
      (let* ((nl (string-search "\n" text pos))
             (line-end (if (and nl (< nl to)) nl to))
             (line (substring text pos line-end)))
        (cond
         ((string-match "\\`[ \t]*\\(`\\{3,\\}\\|~\\{3,\\}\\)" line)
          (let ((marker (match-string 1 line))
                (bare (string-match-p "\\`[ \t]*\\'"
                                      (substring line (match-end 0)))))
            (if fence
                (when (and bare
                           (eq (car fence) (aref marker 0))
                           (>= (length marker) (cdr fence)))
                  (setq fence nil))
              (setq fence (cons (aref marker 0) (length marker))))))
         (fence nil)
         (t
          (when (string-match etaf-md--container-close line)
            (setq depth (if (and (integerp depth) (> depth 0))
                            (1- depth)
                          'unbalanced)))
          (when (and (integerp depth)
                     (string-match etaf-md--container-open line))
            (setq depth (1+ depth)))
          (when (string-search "[^" line)
            (setq footnote t))
          (when (or (string-match-p "\\` ? ? ?\\[[^^\n]+\\]:[ \t]*" line)
                    (string-match-p "\\`\\*\\[[^\n]+\\]:[ \t]*" line))
            (setq doc-def t))))
        (setq pos (1+ line-end))))
    (list :fence fence :depth depth :footnote footnote :doc-def doc-def)))

(defun etaf-md--blocks-have-heading-p (blocks)
  "Return non-nil when any block in BLOCKS (or inside containers) is a heading."
  (cl-some (lambda (block)
             (pcase (plist-get block :type)
               ('heading t)
               ('container (etaf-md--blocks-have-heading-p
                            (plist-get block :children)))))
           blocks))

(defun etaf-md--recompute-outline-copying (blocks)
  "Recompute unique heading ids across BLOCKS without mutating shared headings.
Returns `(OUTLINE UPDATED-BLOCKS CHANGED-INDICES)'."
  (let ((seen (make-hash-table :test #'equal))
        (used (make-hash-table :test #'equal))
        (outline nil)
        (changed-indices nil))
    (cl-labels
        ((walk-one (block)
           (pcase (plist-get block :type)
             ('heading
              (let* ((text (string-trim
                            (etaf-md--heading-plain-text
                             (plist-get block :children))))
                     (base (etaf-md--heading-slug text))
                     (count (1+ (or (gethash base seen) 0)))
                     (id (if (= count 1) base (format "%s-%d" base count))))
                (while (gethash id used)
                  (setq count (1+ count)
                        id (format "%s-%d" base count)))
                (puthash base count seen)
                (puthash id t used)
                (push (list (plist-get block :level) text id) outline)
                (if (equal (plist-get block :id) id)
                    (cons block nil)
                  (cons (plist-put (copy-sequence block) :id id) t))))
             ('container
              (let ((any nil) (kids nil))
                (dolist (child (plist-get block :children))
                  (let ((res (walk-one child)))
                    (when (cdr res) (setq any t))
                    (push (car res) kids)))
                (if any
                    (cons (plist-put (copy-sequence block) :children (nreverse kids)) t)
                  (cons block nil))))
             (_ (cons block nil)))))
      (let ((updated nil) (idx 0))
        (dolist (block blocks)
          (let ((res (walk-one block)))
            (when (cdr res) (push idx changed-indices))
            (push (car res) updated))
          (setq idx (1+ idx)))
        (list (nreverse outline) (nreverse updated) (nreverse changed-indices))))))

(defun etaf-md--blocks-ordered-p (blocks size)
  "Return non-nil when BLOCKS name increasing ranges inside SIZE characters."
  (let ((edge 0) (ok t))
    (dolist (block blocks)
      (let ((begin (plist-get block :begin))
            (end (plist-get block :end)))
        (unless (and (integerp begin) (integerp end)
                     (<= edge begin) (<= begin end) (<= end size))
          (setq ok nil))
        (setq edge end)))
    ok))

(defun etaf-md--splice-build-result (session contents old-document children
                                             window-info)
  "Parse local slice described by WINDOW-INFO and assemble splice result plist."
  (let* ((head (plist-get window-info :head))
         (tail (plist-get window-info :tail))
         (from (plist-get window-info :from))
         (to (plist-get window-info :to))
         (to-new (plist-get window-info :to-new))
         (delta (plist-get window-info :delta))
         (provisional (plist-get window-info :provisional))
         (new-fence (plist-get window-info :new-fence))
         (prev-prov (plist-get window-info :prev-prov))
         (prov-covered (plist-get window-info :prov-covered))
         (raw-slice (substring contents from to-new))
         (slice-len (length raw-slice))
         (slice-with-close
          (if provisional
              (concat raw-slice
                      (unless (string-suffix-p "\n" raw-slice) "\n")
                      (make-string (cdr new-fence) (car new-fence))
                      "\n")
            raw-slice))
         (doc-defs (plist-get old-document :doc-defs))
         (parse-input (if (and doc-defs (not (string-empty-p doc-defs)))
                          (concat slice-with-close "\n\n" doc-defs "\n")
                        slice-with-close))
         (fragment (etaf-md--parse parse-input (etaf-md--flavor-for session contents) t))
         (frag-blocks (cl-remove-if-not
                       (lambda (block)
                         (let ((b (plist-get block :begin)))
                           (and (integerp b) (< b slice-len))))
                       (plist-get fragment :children)))
         (middle (mapcar (lambda (block)
                           (let* ((b (plist-get block :begin))
                                  (e (min slice-len (plist-get block :end)))
                                  (shifted (car (etaf-md--shift-blocks (list block) from))))
                             (setq shifted (plist-put shifted :begin (+ from b)))
                             (plist-put shifted :end (+ from e))))
                         frag-blocks))
         (suffix (mapcar (lambda (block)
                           (let ((copy (copy-sequence block)))
                             (setq copy (plist-put copy :begin
                                                   (+ delta (plist-get block :begin))))
                             (plist-put copy :end (+ delta (plist-get block :end)))))
                         (nthcdr tail children)))
         (spliced (append (seq-take children head) middle suffix)))
    (when (etaf-md--blocks-ordered-p spliced (length contents))
      (let* ((old-mid (cl-subseq children head tail))
             (headings-touched (or (etaf-md--blocks-have-heading-p old-mid)
                                   (etaf-md--blocks-have-heading-p middle)))
             (new-doc (copy-sequence old-document))
             (full-reconcile nil))
        (when headings-touched
          (pcase-let* ((`(,outline ,updated ,changed-idx)
                        (etaf-md--recompute-outline-copying spliced)))
            (setq spliced updated)
            (setq new-doc (plist-put new-doc :outline outline))
            (when (and (null (cdr (assoc "title" (plist-get new-doc :meta))))
                       (car outline))
              (setq new-doc (plist-put new-doc :title (nth 1 (car outline)))))
            (when (cl-some (lambda (i) (or (< i head) (>= i (+ head (length middle)))))
                           changed-idx)
              (setq full-reconcile t))))
        (setq new-doc (plist-put new-doc :children spliced))
        (list :document new-doc
              :head head :tail tail :middle-count (length middle)
              :delta delta :full-reconcile full-reconcile
              :provisional
              (cond
               (provisional (cons from to-new))
               ((and prev-prov (not prov-covered))
                (if (<= to (car prev-prov))
                    (cons (+ (car prev-prov) delta) (+ (cdr prev-prov) delta))
                  prev-prov))
               (t nil)))))))

(defun etaf-md--splice-parse (session contents old-text old-document
                                      &optional dirty-span live-p)
  "Return splice result plist for CONTENTS, or nil when a whole parse is needed."
  (let* ((delta (- (length contents) (length old-text)))
         (span (if (and dirty-span
                        (= (- (nth 2 dirty-span) (nth 1 dirty-span)) delta)
                        (<= 0 (nth 0 dirty-span) (nth 1 dirty-span) (length old-text))
                        (<= 0 (nth 0 dirty-span) (nth 2 dirty-span) (length contents)))
                   dirty-span
                 (etaf-md--changed-span old-text contents)))
         (old-start (nth 0 span))
         (old-end (nth 1 span))
         (prev-prov (plist-get session :provisional-fence-span))
         (prov-overlap (and prev-prov
                            (<= old-start (cdr prev-prov))
                            (<= (car prev-prov) old-end)))
         (children (plist-get old-document :children))
         (count (length children)))
    (when prov-overlap
      (setq old-start (min old-start (car prev-prov))
            old-end (max old-end (min (length old-text) (cdr prev-prov)))))
    (when (and (or live-p (null prev-prov))
               children
               (seq-every-p (lambda (block)
                              (and (integerp (plist-get block :begin))
                                   (integerp (plist-get block :end))))
                            children))
      (let* ((front-old (etaf-md--front-matter-end old-text))
             (front-new (etaf-md--front-matter-end contents))
             (first (or (cl-position-if (lambda (block)
                                          (>= (or (plist-get block :end) 0) old-start))
                                        children)
                        count))
             (after (or (cl-position-if (lambda (block)
                                          (> (or (plist-get block :begin) 0) old-end))
                                        children)
                        count))
             (head (max 0 (- first etaf-md--reparse-neighbours)))
             (tail (min count (+ after etaf-md--reparse-neighbours)))
             (from (if (> head 0) (plist-get (nth (1- head) children) :end) front-old))
             (to (if (< tail count) (plist-get (nth tail children) :begin) (length old-text)))
             (to-new (+ to delta)))
        (when (and (= front-old front-new)
                   (>= old-start front-old)
                   (<= from old-start)
                   (<= old-end to)
                   (<= from to-new (length contents)))
          (let* ((old-state (etaf-md--region-fence-state old-text from to))
                 (new-state (etaf-md--region-fence-state contents from to-new))
                 (old-fence (plist-get old-state :fence))
                 (new-fence (plist-get new-state :fence))
                 (old-depth (plist-get old-state :depth))
                 (new-depth (plist-get new-state :depth))
                 (prov-covered (and prev-prov (<= from (car prev-prov)) (<= (cdr prev-prov) to)))
                 (old-fence-ok (or (null old-fence) prov-covered))
                 (provisional (and live-p old-fence-ok new-fence
                                   (eql old-depth 0) (eql new-depth 0))))
            (when (and old-fence-ok
                       (or (null new-fence) provisional)
                       (eql old-depth 0) (eql new-depth 0)
                       (not (plist-get old-state :footnote))
                       (not (plist-get new-state :footnote))
                       (not (plist-get old-state :doc-def))
                       (not (plist-get new-state :doc-def)))
              (etaf-md--splice-build-result
               session contents old-document children
               (list :head head :tail tail :from from :to to :to-new to-new
                     :delta delta :provisional provisional :new-fence new-fence
                     :prev-prov prev-prov :prov-covered prov-covered)))))))))

(defun etaf-md--parse-changed (session contents &optional dirty-span live-p)
  "Return `(DOCUMENT . SPLICE-INFO)' for CONTENTS, parsing only what changed."
  (let* ((flavor (etaf-md--flavor-for session contents))
         (cached (plist-get session :parsed))
         (same-text (and cached (equal (car cached) contents)
                         (or live-p (null (plist-get session :provisional-fence-span)))))
         (splice nil)
         (document
          (cond
           ((null cached)
            (plist-put session :provisional-fence-span nil)
            (etaf-md--parse contents flavor))
           (same-text
            (cdr cached))
           (t
            (let ((res (etaf-md--splice-parse
                        session contents (car cached) (cdr cached)
                        dirty-span live-p)))
              (if res
                  (progn
                    (plist-put session :provisional-fence-span
                               (plist-get res :provisional))
                    (unless (plist-get res :full-reconcile)
                      (setq splice res))
                    (plist-get res :document))
                (plist-put session :provisional-fence-span nil)
                (etaf-md--parse contents flavor)))))))
    (plist-put session :parsed (cons contents document))
    (cons document splice)))

(provide 'etaf-md-splice)
;;; etaf-md-splice.el ends here
