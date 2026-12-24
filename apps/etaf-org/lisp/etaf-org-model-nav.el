;;; etaf-org-model-nav.el --- Section folding, filtering, outline locate and source-line sync -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal session model module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc)
(require 'etaf-org-parse)
(require 'etaf-org-state)

(defun etaf-org-outline (session)
  "Return SESSION's outline as `(LEVEL TITLE ID TODO TAGS)' entries."
  (copy-tree (plist-get (etaf-org--read session :document) :outline)))

(defun etaf-org--build-section-cells (session document)
  "Create or retain SESSION's per-section fold cells for DOCUMENT.
Honors `#+STARTUP:' initial fold directives (`overview', `content',
`show2levels', `show3levels', `showall', `showeverything', `nofold')."
  (let* ((existing (plist-get session :sections))
         (startup (plist-get document :startup))
         (cells (make-hash-table :test #'equal)))
    (etaf-org--walk-sections
     (plist-get document :sections)
     (lambda (section)
       (let* ((id (etaf-org-section-id section))
              (lv (etaf-org-section-level section))
              (old (and (hash-table-p existing) (gethash id existing)))
              (state (cond
                      ((or (etaf-org-section-commented section)
                           (etaf-org-section-archived section)
                           (etaf-org-section-excluded section))
                       'folded)
                      ((memq startup '(overview folded)) 'folded)
                      ((eq startup 'show2levels)
                       (if (< lv 2) 'open 'folded))
                      ((eq startup 'show3levels)
                       (if (< lv 3) 'open 'folded))
                      (t 'open))))
         (puthash id
                  (list :fold (or (plist-get old :fold)
                                  (etaf-ref state :name 'org-fold)))
                  cells))))
    (plist-put session :sections cells)))

(defun etaf-org--fold-cell (session id)
  "Return SESSION's fold cell of section ID."
  (when-let* ((ht (plist-get session :sections)))
    (plist-get (gethash id ht) :fold)))

(defun etaf-org--fold-state (session id)
  "Return the fold state of SESSION's section ID."
  (when-let* ((cell (etaf-org--fold-cell session id)))
    (etaf-value cell)))

(defun etaf-org--section-by-id (session id)
  "Return SESSION's section struct whose id is ID."
  (let* ((doc (etaf-org--read session :document))
         (ht (plist-get doc :section-by-id)))
    (or (and (hash-table-p ht) (gethash id ht))
        (let ((found nil))
          (etaf-org--walk-sections
           (plist-get doc :sections)
           (lambda (section)
             (when (equal (etaf-org-section-id section) id)
               (setq found section))))
          found))))

(defun etaf-org-fold (session id state)
  "Set the fold STATE of SESSION's section ID and return SESSION.
STATE is `folded', `children' or `open'."
  (unless (memq state '(folded children open))
    (signal 'etaf-org-error (list (format "Unknown fold state: %S" state))))
  (let ((cell (etaf-org--fold-cell session id)))
    (unless cell
      (signal 'etaf-org-error (list (format "Unknown section: %s" id))))
    (if (eq state 'children)
        (etaf-batch
          (when-let* ((section (etaf-org--section-by-id session id)))
            (etaf-org--walk-sections
             (etaf-org-section-children section)
             (lambda (child)
               (when-let* ((child-cell (etaf-org--fold-cell
                                        session (etaf-org-section-id child))))
                 (etaf-set-value child-cell 'folded)))))
          (etaf-set-value cell state))
      (etaf-set-value cell state)))
  session)

(defun etaf-org-folded-p (session id)
  "Return non-nil when SESSION's section ID is folded."
  (eq (etaf-org--fold-state session id) 'folded))

(defun etaf-org-fold-all (session state)
  "Set every section of SESSION to fold STATE in one batch and return SESSION."
  (unless (memq state '(folded children open))
    (signal 'etaf-org-error (list (format "Unknown fold state: %S" state))))
  (etaf-batch
    (maphash (lambda (_id cell)
               (etaf-set-value (plist-get cell :fold) state))
             (plist-get session :sections)))
  session)

(defun etaf-org--toggle-fold (session id)
  "Advance fold state of SESSION's section ID (`folded' -> `children' -> `open')."
  (let* ((section (etaf-org--section-by-id session id))
         (current (etaf-org--fold-state session id))
         (has-children (and section (etaf-org-section-children section)))
         (next (pcase current
                 ('folded (if has-children 'children 'open))
                 ('children 'open)
                 (_ 'folded))))
    (etaf-org-fold session id next)
    next))

(defun etaf-org--cycle-global (session)
  "Cycle document-wide fold state between `overview' and `content'."
  (let ((next (if (eq (plist-get session :global-state) 'overview)
                  'content
                'overview)))
    (plist-put session :global-state next)
    (etaf-org-fold-all session (if (eq next 'content) 'open 'folded))
    next))

(defun etaf-org--section-self-matches-p (section filter)
  "Return non-nil when SECTION itself matches FILTER query string."
  (let ((tokens (split-string (string-trim (or filter "")) "[ \t]+" t))
        (todo (or (etaf-org-section-todo section) ""))
        (prio (or (etaf-org-section-priority section) ""))
        (title (downcase (or (etaf-org-section-title-plain section) "")))
        (tags (mapcar #'downcase (etaf-org-section-effective-tags section)))
        (ok t))
    (dolist (tok tokens)
      (when ok
        (let ((ltok (downcase tok)))
          (cond
           ((string-prefix-p ":" ltok)
            (let ((tag (string-trim ltok ":" ":")))
              (unless (member tag tags) (setq ok nil))))
           ((string-prefix-p "todo:" ltok)
            (unless (equal (downcase todo) (substring ltok 5)) (setq ok nil)))
           ((string-prefix-p "#" ltok)
            (unless (equal (downcase prio) (substring ltok 1)) (setq ok nil)))
           ((string-prefix-p "!" ltok)
            (let ((neg (substring ltok 1)))
              (when (or (string-match-p (regexp-quote neg) title)
                        (member neg tags)
                        (equal (downcase todo) neg))
                (setq ok nil))))
           (t
            (unless (or (string-match-p (regexp-quote ltok) title)
                        (equal (downcase todo) ltok)
                        (member ltok tags))
              (setq ok nil)))))))
    ok))

(defun etaf-org--section-matches-filter-p (section filter)
  "Return non-nil when SECTION or any descendant matches FILTER."
  (or (null filter)
      (string-blank-p filter)
      (etaf-org--section-self-matches-p section filter)
      (cl-some (lambda (child)
                 (etaf-org--section-matches-filter-p child filter))
               (etaf-org-section-children section))))

(defun etaf-org-set-filter (session filter)
  "Set live section FILTER string on SESSION (nil or empty clears it)."
  (let ((norm (and (stringp filter)
                   (not (string-blank-p filter))
                   (string-trim filter))))
    (etaf-org--write session :filter norm))
  session)

(defun etaf-org--clear-filter (session)
  "Clear active section filter on SESSION."
  (etaf-org-set-filter session nil))

;;; ---------------------------------------------------------------------------
;;; Published entries & Per-block reactive slots
;;; ---------------------------------------------------------------------------

(defun etaf-org--buffer (session)
  "Return SESSION's buffer, or current buffer when mounted headlessly."
  (let ((buffer (plist-get session :buffer)))
    (cond
     ((buffer-live-p buffer) buffer)
     ((etaf-runtime-for-buffer (current-buffer)) (current-buffer))
     (t nil))))

(defun etaf-org--runtime (session)
  "Return SESSION's mounted Runtime, or nil."
  (when-let* ((buffer (etaf-org--buffer session)))
    (etaf-runtime-for-buffer buffer)))

(defun etaf-org--flush (session)
  "Flush SESSION's runtime when mounted."
  (when-let* ((runtime (etaf-org--runtime session)))
    (etaf-runtime-flush runtime)))

(defun etaf-org--positions (session)
  "Return `(ID . POSITION)' for every rendered heading of SESSION."
  (let ((runtime (etaf-org--runtime session))
        (result nil))
    (when runtime
      (let ((entries (etaf-runtime-host-props-entries runtime)))
        (when (and entries
                   (null (etaf-host-ref-position runtime (car (car entries)))))
          (etaf-runtime-flush runtime)))
      (dolist (entry (etaf-runtime-host-props-entries runtime))
        (let ((id (plist-get (cdr entry) :id)))
          (when (and (stringp id) (string-prefix-p "org-section-" id))
            (when-let* (((etaf-host-ref-live-p runtime (car entry)))
                      (position (etaf-host-ref-position runtime (car entry))))
            (push (cons (substring id 12) position) result))))))
    (nreverse result)))

(defun etaf-org--position (session id)
  "Return the buffer position of section ID's heading in SESSION."
  (cdr (assoc id (etaf-org--positions session))))

(defun etaf-org--scrollable-ancestor-p (runtime ref)
  "Return non-nil when REF sits inside a scrolling Host in RUNTIME."
  (let* ((ancestries (etaf-runtime-host-ancestries runtime (list ref)))
         (lineage (cdr (gethash ref ancestries))))
    (cl-some (lambda (anc)
               (memq (plist-get (etaf-runtime-host-props-for runtime anc) :overflow)
                     '(scroll auto)))
             lineage)))

(defvar etaf-org--locating-from-outline nil
  "Non-nil while navigating from a click or activation inside `*ETAF Org Outline*'.")

(defun etaf-org--toc-row-ref (id)
  "Return the static host ref symbol for Org TOC row ID."
  (when (and (stringp id) (not (string-empty-p id)))
    (etaf-doc-outline-row-ref id "etaf-org-toc-row")))

(defun etaf-org--sync-outline-viewport (session id &optional keep-viewport)
  "Sync SESSION's open outline buffer to section ID."
  (etaf-doc-outline-sync-viewport
   (plist-get session :toc-buffer)
   (etaf-org--toc-row-ref id)
   keep-viewport
   (lambda () (equal id (etaf-org--read session :active-section)))))

(defun etaf-org--locate-id (session id)
  "Move point to SESSION's section ID (pushing mark) and bring it into view."
  (let* ((buffer (etaf-org--buffer session))
         (runtime (etaf-org--runtime session))
         (ref (etaf-org--section-ref id))
         (keep-outline-vp etaf-org--locating-from-outline)
         (in-scroller nil))
    (when (buffer-live-p buffer)
      (plist-put session :resize-anchor-line nil)
      (plist-put session :locate-gen (1+ (or (plist-get session :locate-gen) 0)))
      (etaf-org--write session :active-section id)
      (when (etaf-org--read session :toc-open)
        (etaf-org--sync-outline-viewport session id keep-outline-vp))
      (when (etaf-host-ref-live-p runtime ref)
        (setq in-scroller (etaf-org--scrollable-ancestor-p runtime ref))
        (when in-scroller
          (etaf-scroll-into-view runtime ref 'start)
          (etaf-runtime-flush runtime)))
      (when-let* ((position (etaf-org--position session id)))
        (with-current-buffer buffer
          (push-mark (point) t)
          (goto-char position)
          (unless in-scroller
            (skip-chars-forward " \t\n")
            (beginning-of-line))
          (let ((pt (point)))
            (when-let* ((window (get-buffer-window buffer t)))
              (set-window-point window pt)
              (unless in-scroller
                (with-selected-window window
                  (goto-char pt)
                  (recenter 0))))))
        position))))

(defun etaf-org--sync-active-section (session &optional force)
  "Update SESSION's `:active-section' ref to match point in its preview buffer.
Runs only when the outline side window is open unless FORCE is non-nil."
  (when (and session (or force (etaf-org--read session :toc-open)))
    (when-let* ((id (etaf-org--reading-section session)))
      (unless (equal id (etaf-org--read session :active-section))
        (etaf-org--write session :active-section id)
        (when (etaf-org--read session :toc-open)
          (etaf-org--sync-outline-viewport session id nil))))))

(defun etaf-org--ancestor-path (session id)
  "Return the ids of ID's ancestors in SESSION, outermost first."
  (let* ((outline (etaf-org-outline session))
         (idx (cl-position id outline
                           :key (lambda (entry) (nth 2 entry))
                           :test #'equal)))
    (when idx
      (let ((level (nth 0 (nth idx outline)))
            (before (nreverse (cl-subseq outline 0 idx)))
            (result nil))
        (dolist (entry before)
          (when (and (> level 1) (< (nth 0 entry) level))
            (push (nth 2 entry) result)
            (setq level (nth 0 entry))))
        result))))

(defun etaf-org--reveal (id session)
  "Open every ancestor of section ID in SESSION."
  (let ((changed nil))
    (when id
      (dolist (ancestor (etaf-org--ancestor-path session id))
        (unless (eq (etaf-org--fold-state session ancestor) 'open)
          (etaf-org-fold session ancestor 'open)
          (setq changed t))))
    changed))

(defun etaf-org-locate (session index)
  "Move point to SESSION's outline heading INDEX and recenter."
  (let ((entry (nth index (etaf-org-outline session))))
    (when entry
      (let ((id (nth 2 entry)))
        (etaf-org--reveal id session)
        (etaf-org--flush session)
        (etaf-org--locate-id session id)))))

(defun etaf-org--reading-section (session)
  "Return the id of the section that contains point's line in SESSION, or nil."
  (let* ((buffer (etaf-org--buffer session))
         (line-end (if (buffer-live-p buffer)
                       (with-current-buffer buffer (line-end-position))
                     0))
         (found nil))
    (dolist (cell (etaf-org--positions session))
      (when (<= (cdr cell) line-end)
        (setq found (car cell))))
    found))

(defun etaf-org--adjacent-heading (session direction)
  "Move point to the next visible heading in DIRECTION."
  (let* ((buffer (etaf-org--buffer session))
         (line-end (if (buffer-live-p buffer)
                       (with-current-buffer buffer (line-end-position))
                     0))
         (positions (etaf-org--positions session))
         (current (and (< direction 0) (etaf-org--reading-section session)))
         (reference (or (and current (cdr (assoc current positions))) line-end))
         (target (if (> direction 0)
                     (cl-find-if (lambda (cell) (> (cdr cell) line-end)) positions)
                   (car (last (cl-remove-if-not
                               (lambda (cell) (< (cdr cell) reference))
                               positions))))))
    (when target
      (etaf-org--locate-id session (car target)))))

(defun etaf-org--host-source-line (session props)
  "Extract 1-based Org source line from host PROPS in SESSION, or nil."
  (when-let* ((id (plist-get props :id))
              ((stringp id)))
    (cond
     ((string-prefix-p "org-section-" id)
      (when-let* ((sec (etaf-org--section-by-id session (substring id 12))))
        (etaf-org-section-line-start sec)))
     ((string-match "\\`org-line-\\([0-9]+\\)-" id)
      (string-to-number (match-string 1 id))))))

(defun etaf-org--source-line-at-point (session)
  "Return 1-based Org source line number corresponding to point in SESSION."
  (let* ((runtime (etaf-org--runtime session))
         (buffer (etaf-org--buffer session))
         (pt (if (buffer-live-p buffer) (with-current-buffer buffer (point)) 1))
         (best-pos -1)
         (best-line 1))
    (when runtime
      (dolist (entry (etaf-runtime-host-props-entries runtime))
        (when-let* ((lstart (etaf-org--host-source-line session (cdr entry)))
                    ((etaf-host-ref-live-p runtime (car entry)))
                    (pos (etaf-host-ref-position runtime (car entry))))
          (when (and (<= pos pt) (>= pos best-pos))
            (setq best-pos pos best-line lstart)))))
    best-line))

(defun etaf-org--position-for-source-line (session target-line)
  "Return preview buffer position proportionally aligned to 1-based TARGET-LINE."
  (let ((runtime (etaf-org--runtime session))
        (buffer (etaf-org--buffer session))
        (pairs nil))
    (when runtime
      (dolist (entry (etaf-runtime-host-props-entries runtime))
        (when-let* ((lstart (etaf-org--host-source-line session (cdr entry)))
                    ((etaf-host-ref-live-p runtime (car entry)))
                    (pos (etaf-host-ref-position runtime (car entry))))
          (push (cons lstart pos) pairs))))
    (setq pairs (sort pairs (lambda (a b) (< (car a) (car b)))))
    (cond
     ((null pairs)
      (when (buffer-live-p buffer)
        (with-current-buffer buffer (point-min))))
     ((<= target-line (caar pairs))
      (if (and (<= target-line 1) (buffer-live-p buffer))
          (with-current-buffer buffer (point-min))
        (cdar pairs)))
     (t
      (let ((prev (car pairs))
            (next nil))
        (dolist (p (cdr pairs))
          (cond
           ((<= (car p) target-line) (setq prev p))
           ((null next) (setq next p))))
        (if (and next (> (car next) (car prev)) (> (cdr next) (cdr prev)))
            (let* ((ratio (/ (float (- target-line (car prev)))
                             (float (- (car next) (car prev)))))
                   (interp (round (+ (cdr prev) (* ratio (- (cdr next) (cdr prev)))))))
              (max (cdr prev) (min (cdr next) interp)))
          (cdr prev)))))))

;;; ---------------------------------------------------------------------------
;;; Targets, Links, Lightbox & Peek Cards
;;; ---------------------------------------------------------------------------

(provide 'etaf-org-model-nav)
;;; etaf-org-model-nav.el ends here
