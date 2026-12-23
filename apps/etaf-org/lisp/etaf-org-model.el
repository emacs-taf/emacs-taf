;;; etaf-org-model.el --- Session state, publishing, navigation & actions -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Session state of `etaf-org'.  A session is a plist of reactive cells
;; holding the parsed and derived document, palette, measure, viewport width,
;; per-section fold cells, per-block reactive cells & local widget state,
;; TOC visibility/docking, spoiler toggle, live section filter, peek card,
;; and media lightbox state.
;;
;; Publishing attaches local media sizes, L1 workspace snapshots, cached
;; MathJax/Mermaid/diagram pictures, and QR codes outside `:render', preserving
;; stable block slots so unchanged blocks never repaint and async results
;; repaint only their owning block.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-shell)
(require 'etaf-org-cache)
(require 'etaf-org-theme)
(require 'etaf-org-node)
(require 'etaf-org-env)
(require 'etaf-org-parse)
(require 'etaf-org-derive)
(require 'etaf-org-assets)
(require 'etaf-org-typeset)
(require 'etaf-org-qrcode)
(require 'etaf-org-views)

(declare-function etaf-org-open "etaf-org-app" (&optional source))
(declare-function etaf-org--preview-command-p "etaf-org-app" (_symbol buffer))
(declare-function org-id-find "org-id" (id &optional markerp))

(defcustom etaf-org-width-min 40
  "Narrowest reading measure, in character cells."
  :type 'integer
  :group 'etaf-org)

(defcustom etaf-org-width-max 96
  "Widest reading measure, in character cells."
  :type 'integer
  :group 'etaf-org)

(defcustom etaf-org-toc-side 'left
  "Side of the frame where the independent TOC side window opens.
Set to `left' (the default) or `right'."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right))
  :group 'etaf-org)

(defcustom etaf-org-toc-width 28
  "Width of the independent TOC side window, in character cells.
Clamped between 18 and 52 columns."
  :type 'integer
  :group 'etaf-org)

(defconst etaf-org--toc-width-min 18
  "Narrowest width of the independent TOC side window, in character cells.")

(defconst etaf-org--toc-width-max 52
  "Widest width of the independent TOC side window, in character cells.")

(defconst etaf-org--audio-extensions
  '("mp3" "wav" "ogg" "flac" "m4a" "aac" "opus")
  "Audio file extensions recognized as playable audio media cards.")

(defun etaf-org--section-ref (id)
  "Return the deterministic host ref symbol for Org section ID."
  (when (and (stringp id) (not (string-empty-p id)))
    (intern (concat "etaf-org-section-" id))))

(defun etaf-org--footnote-ref (label)
  "Return the deterministic host ref symbol for Org footnote LABEL."
  (when (and (stringp label) (not (string-empty-p label)))
    (intern (concat "etaf-org-fn-" label))))

(defun etaf-org--clamp-toc-width (width)
  "Clamp TOC WIDTH to valid side-window columns."
  (let ((base (if (integerp width) width etaf-org-toc-width)))
    (max etaf-org--toc-width-min (min etaf-org--toc-width-max base))))

(defcustom etaf-org-image-max-height 24
  "Tallest image, in text lines."
  :type 'integer
  :group 'etaf-org)

;;; ---------------------------------------------------------------------------
;;; Reactive Refs
;;; ---------------------------------------------------------------------------

(defun etaf-org--ref (session key)
  "Return SESSION's reactive source named KEY."
  (plist-get session key))

(defun etaf-org--read (session key)
  "Return SESSION's current value for KEY, tracked while rendering."
  (when-let* ((ref (etaf-org--ref session key)))
    (etaf-value ref)))

(defun etaf-org--write (session key value)
  "Publish VALUE as SESSION's new value for KEY and return it."
  (when-let* ((ref (etaf-org--ref session key)))
    (unless (equal (etaf-value ref) value)
      (etaf-set-value ref value)))
  value)

;;; ---------------------------------------------------------------------------
;;; Tree walking & Source reading
;;; ---------------------------------------------------------------------------

(defun etaf-org--walk-sections (sections function)
  "Call FUNCTION on every section in SECTIONS."
  (dolist (section sections)
    (funcall function section)
    (etaf-org--walk-sections (etaf-org-section-children section) function)))

(defun etaf-org--walk-blocks (blocks function)
  "Call FUNCTION recursively on every block and `etaf-org-node' in BLOCKS."
  (dolist (block blocks)
    (cond
     ((etaf-org-node-p block)
      (when-let* ((inner (etaf-org-node-block block)))
        (etaf-org--walk-blocks (list inner) function))
      (when-let* ((kids (etaf-org-node-children block)))
        (etaf-org--walk-blocks kids function)))
     ((and (listp block) (keywordp (car block)))
      (funcall function block)
      (when-let* ((children (plist-get block :blocks)))
        (etaf-org--walk-blocks children function))
      (when-let* ((children (plist-get block :children)))
        (etaf-org--walk-blocks children function))
      (dolist (item (plist-get block :items))
        (etaf-org--walk-blocks (plist-get item :blocks) function))))))

(defun etaf-org--walk-document-blocks (document function)
  "Call FUNCTION on every block across DOCUMENT's preamble and sections."
  (when document
    (etaf-org--walk-blocks (plist-get document :preamble) function)
    (etaf-org--walk-sections
     (plist-get document :sections)
     (lambda (section)
       (etaf-org--walk-blocks (etaf-org-section-body section) function)))))

(defun etaf-org--walk-published-section-entries (entries function)
  "Call FUNCTION on every published block across section ENTRIES recursively."
  (dolist (entry entries)
    (dolist (bentry (plist-get entry :body))
      (when-let* ((block (or (when-let* ((slot (plist-get bentry :slot))
                                         (cell (plist-get slot :cell)))
                               (etaf-value cell))
                             (plist-get bentry :block))))
        (etaf-org--walk-blocks (list block) function)))
    (etaf-org--walk-published-section-entries
     (plist-get entry :children) function)))

(defun etaf-org--walk-published-blocks (document function)
  "Call FUNCTION on every published (asset-attached) block in DOCUMENT order."
  (when document
    (if (or (plist-get document :preamble-entries)
            (plist-get document :section-entries))
        (progn
          (dolist (bentry (plist-get document :preamble-entries))
            (when-let* ((block (or (when-let* ((slot (plist-get bentry :slot))
                                               (cell (plist-get slot :cell)))
                                     (etaf-value cell))
                                   (plist-get bentry :block))))
              (etaf-org--walk-blocks (list block) function)))
          (etaf-org--walk-published-section-entries
           (plist-get document :section-entries) function))
      (etaf-org--walk-document-blocks document function))))

(defun etaf-org--remote-url-p (target)
  "Return non-nil when TARGET is a remote resource."
  (and (stringp target)
       (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*://" target)))

(defun etaf-org--read-source (file)
  "Return FILE's text, signaling `etaf-org-error' on failure."
  (unless (file-readable-p file)
    (signal 'etaf-org-error (list (format "Cannot read file: %s" file))))
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defun etaf-org--parse-text (text session &optional live-p)
  "Parse TEXT for SESSION (with optional LIVE-P provisional block closing)."
  (condition-case err
      (let* ((setup-lines (etaf-org-assets-collect-setupfiles session text))
             (doc (etaf-org--parse text
                                   :file (plist-get session :file)
                                   :flavor (plist-get session :flavor)
                                   :setup-lines setup-lines
                                   :live-p live-p)))
        (setq doc (etaf-org-derive doc (plist-get session :today)))
        (let ((bib (etaf-org-assets-load-bibliographies session doc)))
          (plist-put doc :bibliography bib)))
    (etaf-org-error (signal 'etaf-org-error (cdr err)))
    (error (signal 'etaf-org-error (cdr err)))))

;;; ---------------------------------------------------------------------------
;;; Media resolution (publish-time, zero network I/O in headless)
;;; ---------------------------------------------------------------------------

(defun etaf-org--link-file (target dir)
  "Return TARGET as an absolute file name relative to DIR, or nil."
  (let* ((raw (if (string-prefix-p "file:" target)
                  (substring target 5)
                target))
         (path (car (split-string raw "::")))
         (path (if (string-prefix-p "attachment:" (or path ""))
                   (substring path 11)
                 path)))
    (when (and path (not (string-empty-p path))
               (not (etaf-org--remote-url-p path)))
      (expand-file-name path (or dir default-directory)))))

(defun etaf-org--lone-link (block)
  "Return the single link of a paragraph BLOCK, or nil."
  (when (eq (plist-get block :type) 'paragraph)
    (let ((inlines (cl-remove-if
                    (lambda (node)
                      (and (eq (plist-get node :type) 'text)
                           (string-blank-p (or (plist-get node :text) ""))))
                    (plist-get block :inlines))))
      (and (= 1 (length inlines))
           (eq (plist-get (car inlines) :type) 'link)
           (car inlines)))))

(defun etaf-org--resolve-image-link (link session &optional allow-extensionless)
  "Return a `:media' image/animation descriptor for Org LINK in SESSION, or nil."
  (let ((kind (plist-get link :kind))
        (target (plist-get link :target))
        (desc (plist-get link :desc)))
    (cond
     ((memq kind '(file other fuzzy attachment))
      (let* ((path (etaf-org--link-file target (plist-get session :dir)))
             (ext (and path (downcase (or (file-name-extension path) ""))))
             (image (member ext etaf-org--image-extensions))
             (probe (and image path (etaf-media-probe path)))
             (exists (and probe (plist-get probe :exists))))
        (when image
          (list :path path
                :kind (or (and probe (plist-get probe :kind)) 'image)
                :exists exists
                :width (and probe (plist-get probe :width))
                :height (and probe (plist-get probe :height))
                :playable (and probe (plist-get probe :playable))
                :alt (when desc (etaf-org-inline-plain-text desc))))))
     ((and (eq kind 'url)
           target
           (etaf-org-cache--image-url-p target allow-extensionless))
      (let* ((cached (etaf-org-cache-image-path target))
             (probe (and cached (etaf-media-probe cached)))
             (exists (and probe (plist-get probe :exists))))
        (list :path (or cached target)
              :remote-url target
              :kind (or (and probe (plist-get probe :kind)) 'image)
              :exists exists
              :width (and probe (plist-get probe :width))
              :height (and probe (plist-get probe :height))
              :playable (and probe (plist-get probe :playable))
              :alt (when desc (etaf-org-inline-plain-text desc))))))))

(defun etaf-org--resolve-inline-media (inlines session)
  "Attach `:media' descriptors onto bare image links inside INLINES."
  (let ((changed nil))
    (let ((mapped
           (mapcar
            (lambda (node)
              (cond
               ((and (eq (plist-get node :type) 'link)
                     (null (plist-get node :desc)))
                (if-let* ((media (etaf-org--resolve-image-link node session)))
                    (if (equal media (plist-get node :media))
                        node
                      (setq changed t)
                      (plist-put (copy-sequence node) :media media))
                  node))
               ((plist-get node :children)
                (let ((sub (etaf-org--resolve-inline-media (plist-get node :children) session)))
                  (if (eq sub (plist-get node :children))
                      node
                    (setq changed t)
                    (plist-put (copy-sequence node) :children sub))))
               (t node)))
            inlines)))
      (if changed mapped inlines))))

(defun etaf-org--resolve-image-card-media (block session)
  "Attach pre-probed `:image-card-media' onto `image-card' special BLOCK."
  (if-let* ((src (plist-get (plist-get block :attrs) :src))
            ((and (stringp src) (not (string-blank-p src)))))
      (let* ((is-remote (etaf-doc-cache-http-url-p src))
             (path (if is-remote
                       (or (etaf-org-cache-image-path src) src)
                     (etaf-org--link-file src (plist-get session :dir))))
             (probe (and path (not (etaf-doc-cache-http-url-p path))
                         (etaf-media-probe path)))
             (media (list :path path
                          :src src
                          :remote-url (when is-remote src)
                          :kind (or (and probe (plist-get probe :kind)) 'image)
                          :exists (and probe (plist-get probe :exists) t)
                          :width (and probe (plist-get probe :width))
                          :height (and probe (plist-get probe :height))
                          :playable (and probe (plist-get probe :playable) t))))
        (if (equal media (plist-get block :image-card-media))
            block
          (plist-put (copy-sequence block) :image-card-media media)))
    block))

(defun etaf-org--resolve-table-media (block session)
  "Attach `:media' descriptors onto image links inside Org table BLOCK."
  (let* ((rows (plist-get block :rows))
         (changed nil)
         (new-rows
          (mapcar
           (lambda (row)
             (let* ((cells (plist-get row :cells))
                    (row-changed nil)
                    (new-cells
                     (mapcar
                      (lambda (cell)
                        (let* ((inlines (plist-get cell :inlines))
                               (non-blank
                                (cl-remove-if
                                 (lambda (n)
                                   (and (eq (plist-get n :type) 'text)
                                        (string-blank-p (or (plist-get n :text) ""))))
                                 inlines))
                               (sole-link-p (= 1 (length non-blank)))
                               (cell-changed nil)
                               (new-inlines
                                (mapcar
                                 (lambda (node)
                                   (if (and (eq (plist-get node :type) 'link)
                                            (or (null (plist-get node :desc))
                                                sole-link-p))
                                       (if-let* ((media (etaf-org--resolve-image-link
                                                         node session)))
                                           (if (equal media (plist-get node :media))
                                               node
                                             (setq cell-changed t)
                                             (plist-put (copy-sequence node) :media media))
                                         node)
                                     node))
                                 inlines)))
                          (if cell-changed
                              (progn
                                (setq row-changed t)
                                (plist-put (copy-sequence cell) :inlines new-inlines))
                            cell)))
                      cells)))
               (if row-changed
                   (progn
                     (setq changed t)
                     (plist-put (copy-sequence row) :cells new-cells))
                 row)))
           rows)))
    (if changed
        (plist-put (copy-sequence block) :rows new-rows)
      block)))

(defun etaf-org--resolve-media-block (block session)
  "Attach `:media' descriptor onto BLOCK when it displays images, audio or videos."
  (cond
   ((eq (plist-get block :type) 'table)
    (etaf-org--resolve-table-media block session))
   ((and (eq (plist-get block :type) 'special-block)
         (equal (downcase (or (plist-get block :name) "")) "image-card"))
    (etaf-org--resolve-image-card-media block session))
   (t
    (let ((link (etaf-org--lone-link block)))
      (cond
       ((and link (memq (plist-get link :kind) '(file other fuzzy attachment)))
        (let* ((target (plist-get link :target))
               (path (etaf-org--link-file target (plist-get session :dir)))
               (ext (and path (downcase (or (file-name-extension path) ""))))
               (image (member ext etaf-org--image-extensions))
               (video (member ext etaf-org--video-extensions))
               (audio (member ext etaf-org--audio-extensions)))
          (if (or image video audio)
              (let ((probe (etaf-media-probe path :kind (cond (video 'video) (audio 'audio)))))
                (plist-put (copy-sequence block) :media
                           (list :path path
                                 :kind (or (and (not audio) (plist-get probe :kind))
                                           (cond (video 'video) (audio 'audio) (t 'image)))
                                 :exists (and (or (plist-get probe :exists)
                                                  (and audio path (file-readable-p path)))
                                              t)
                                 :width (plist-get probe :width)
                                 :height (plist-get probe :height)
                                 :duration (plist-get probe :duration)
                                 :playable (and (or (plist-get probe :playable) audio) t)
                                 :attrs (plist-get block :attrs)
                                 :alt (or (plist-get (plist-get block :attrs) :alt)
                                          (when (plist-get link :desc)
                                            (etaf-org-inline-plain-text (plist-get link :desc)))))))
            block)))
       ;; Remote HTTP(S) video URL streams directly without image cache.
       ((and link (eq (plist-get link :kind) 'url)
             (etaf-doc-cache-video-url-p (plist-get link :target)))
        (let* ((url (plist-get link :target))
               (probe (etaf-media-probe url :kind 'video)))
          (plist-put (copy-sequence block) :media
                     (list :path url
                           :remote-url url
                           :kind 'video
                           :exists nil
                           :width nil
                           :height nil
                           :duration nil
                           :playable (and (plist-get probe :playable) t)
                           :attrs (plist-get block :attrs)
                           :alt (or (plist-get (plist-get block :attrs) :alt)
                                    (when (plist-get link :desc)
                                      (etaf-org-inline-plain-text
                                       (plist-get link :desc))))))))
       ;; Remote image/animation URL cached on disk (fetched asynchronously only when mounted).
       ((and link (eq (plist-get link :kind) 'url)
             (etaf-org-cache--image-url-p (plist-get link :target)))
        (let* ((url (plist-get link :target))
               (cached (etaf-org-cache-image-path url))
               (probe (and cached (etaf-media-probe cached))))
          (plist-put (copy-sequence block) :media
                     (list :path (or cached url)
                           :remote-url url
                           :kind (or (and probe (plist-get probe :kind)) 'image)
                           :exists (and probe (plist-get probe :exists))
                           :width (and probe (plist-get probe :width))
                           :height (and probe (plist-get probe :height))
                           :playable (and probe (plist-get probe :playable))
                           :attrs (plist-get block :attrs)
                           :alt (plist-get (plist-get block :attrs) :alt)))))
       ;; Non-lone paragraph: attach inline media onto any bare image links.
       ((and (eq (plist-get block :type) 'paragraph)
             (plist-get block :inlines))
        (let* ((old (plist-get block :inlines))
               (next (etaf-org--resolve-inline-media old session)))
          (if (eq next old) block (plist-put (copy-sequence block) :inlines next))))
       (t block))))))

(defun etaf-org--attach-block-assets (session document block env &optional section)
  "Attach media, L1 snapshots, cached typeset pictures and QR codes to BLOCK."
  (cond
   ((etaf-org-node-p block)
    (let ((copy (etaf-org-node-copy block)))
      (when-let* ((inner (etaf-org-node-block copy)))
        (setf (etaf-org-node-block copy)
              (etaf-org--attach-block-assets session document inner env section)))
      (when-let* ((kids (etaf-org-node-children copy)))
        (setf (etaf-org-node-children copy)
              (mapcar (lambda (ch)
                        (etaf-org--attach-block-assets session document ch env section))
                      kids)))
      copy))
   ((and (listp block) (keywordp (car block)))
    (let ((b (etaf-org--resolve-media-block block session)))
      (setq b (etaf-org-assets-attach-block session document b section))
      (setq b (etaf-org-typeset-attach b env))
      (setq b (etaf-org-qrcode-attach b))
      (when-let* ((kids (plist-get b :blocks)))
        (setq b (plist-put (copy-sequence b) :blocks
                           (mapcar (lambda (k)
                                     (etaf-org--attach-block-assets
                                      session document k env section))
                                   kids))))
      (when-let* ((children (plist-get b :children)))
        (setq b (plist-put (copy-sequence b) :children
                           (mapcar (lambda (ch)
                                     (if (or (etaf-org-node-p ch)
                                             (and (listp ch) (keywordp (car ch))))
                                         (etaf-org--attach-block-assets
                                          session document ch env section)
                                       ch))
                                   children))))
      (when-let* ((items (plist-get b :items)))
        (setq b (plist-put (copy-sequence b) :items
                           (mapcar (lambda (it)
                                     (plist-put (copy-sequence it) :blocks
                                                (mapcar (lambda (k)
                                                          (etaf-org--attach-block-assets
                                                           session document k env section))
                                                        (plist-get it :blocks))))
                                   items))))
      b))
   (t block)))

;;; ---------------------------------------------------------------------------
;;; Section fold cells & Filtering
;;; ---------------------------------------------------------------------------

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

(defun etaf-org--digest (value)
  "Return a stable SHA-1 digest of VALUE."
  (let ((print-circle t)
        (print-length nil)
        (print-level nil))
    (secure-hash 'sha1 (prin1-to-string value))))

(defun etaf-org--register-slot-ids (session block slot)
  "Record SLOT in SESSION's `:id-slots' under any `#+NAME:' or `:id' attr."
  (let ((ht (plist-get session :id-slots)))
    (when (hash-table-p ht)
      (when-let* ((bname (plist-get block :block-name)))
        (puthash bname slot ht))
      (when-let* ((aid (plist-get (plist-get block :attrs) :id)))
        (puthash aid slot ht)))))

(defun etaf-org--block-entry (session document block env published table counts &optional section)
  "Return published entry (with stable reactive slot) for BLOCK."
  (let* ((attached (etaf-org--attach-block-assets session document block env section))
         (digest (concat "b:" (etaf-org--digest attached)))
         (occurrence (1+ (gethash digest counts 0)))
         (key (if (= 1 occurrence) digest (format "%s#%d" digest occurrence)))
         (existing (gethash key published))
         (entry
          (if existing
              (progn
                (etaf-org--register-slot-ids session attached (plist-get existing :slot))
                existing)
            (let* ((cell (etaf-ref attached :name 'org-block-cell))
                   (state (etaf-ref nil :name 'org-block-state))
                   (override (etaf-ref nil :name 'org-block-override))
                   (slot (list :key key :cell cell :state state :override override
                               :section section))
                   (view (etaf-node 'etaf-org-block
                                    (list :key key :session session :slot slot)
                                    nil)))
              (etaf-org--register-slot-ids session attached slot)
              (list :key key :block attached :slot slot :view view)))))
    (puthash digest occurrence counts)
    (puthash key entry table)
    entry))

(defun etaf-org--section-entry (session document section env published table counts)
  "Return published entry of SECTION and record its slots."
  (let* ((body-blocks (cl-remove-if
                       (lambda (block) (eq (plist-get block :type) 'footnote-def))
                       (etaf-org-section-body section)))
         (body (mapcar (lambda (block)
                         (etaf-org--block-entry
                          session document block env published table counts section))
                       body-blocks))
         (children (mapcar (lambda (child)
                             (etaf-org--section-entry
                              session document child env published table counts))
                           (etaf-org-section-children section)))
         (id (etaf-org-section-id section))
         (fold (etaf-org--fold-cell session id))
         (digest (etaf-org--digest
                  (list id
                        (etaf-org-section-level section)
                        (etaf-org-section-number section)
                        (etaf-org-section-todo section)
                        (etaf-org-section-priority section)
                        (etaf-org-section-title section)
                        (etaf-org-section-title-inlines section)
                        (etaf-org-section-tags section)
                        (etaf-org-section-planning section)
                        (etaf-org-section-properties section)
                        (etaf-org-section-logbook section)
                        (etaf-org-section-logbook-text section)
                        (etaf-org-section-archived section)
                        (etaf-org-section-commented section)
                        (mapcar (lambda (e) (plist-get e :key)) body)
                        (mapcar (lambda (e) (plist-get e :key)) children))))
         (key (concat "s:" digest))
         (old (gethash key published))
         (entry (if (and old (eq (plist-get old :fold) fold))
                    old
                  (list :key key :fold fold :section section
                        :body body :children children
                        :view (etaf-node 'etaf-org-section
                                         (list :key key
                                               :section section
                                               :session session
                                               :fold fold
                                               :body (mapcar (lambda (item)
                                                               (plist-get item :view))
                                                             body)
                                               :children (mapcar (lambda (item)
                                                                   (plist-get item :view))
                                                                 children))
                                         nil)))))
    (puthash id body (plist-get session :slots-by-section))
    (puthash key entry table)
    entry))

(defun etaf-org--keyed-document (session document)
  "Replace DOCUMENT's preamble and sections with keyed reactive entries."
  (let* ((published (or (plist-get session :published) (make-hash-table :test #'equal)))
         (table (make-hash-table :test #'equal))
         (counts (make-hash-table :test #'equal))
         (id-slots (make-hash-table :test #'equal))
         (slots-by-sec (make-hash-table :test #'equal))
         (env (etaf-org--env session)))
    (plist-put session :id-slots id-slots)
    (plist-put session :slots-by-section slots-by-sec)
    (let ((preamble (mapcar (lambda (block)
                              (etaf-org--block-entry
                               session document block env published table counts nil))
                            (plist-get document :preamble)))
          (sections (mapcar (lambda (section)
                              (etaf-org--section-entry
                               session document section env published table counts))
                            (plist-get document :sections))))
      (plist-put session :published table)
      (plist-put document :preamble-entries preamble)
      (plist-put document :section-entries sections))))

(defun etaf-org--refresh-block-assets (session)
  "Re-attach assets/pictures on SESSION's existing slots, repainting only diffs."
  (when-let* ((doc (etaf-org--read session :document))
              (published (plist-get session :published)))
    (let ((env (etaf-org--env session))
          (changed nil))
      (etaf-batch
        (maphash
         (lambda (_k entry)
           (when-let* ((slot (plist-get entry :slot))
                       (cell (plist-get slot :cell))
                       (cur (etaf-value cell)))
             (let ((next (etaf-org--attach-block-assets
                          session doc cur env (plist-get slot :section))))
               (unless (equal next cur)
                 (etaf-set-value cell next)
                 (plist-put entry :block next)
                 (setq changed t)))))
         published))
      (when changed
        (etaf-org--flush session)))))

(defun etaf-org--propagate-target (session target-id key value)
  "Propagate reactive state KEY = VALUE to the block slot named TARGET-ID."
  (when-let* ((ht (plist-get session :id-slots))
              (slot (and (hash-table-p ht) (gethash target-id ht)))
              (state-ref (plist-get slot :state)))
    (let ((old (copy-sequence (or (etaf-value state-ref) nil))))
      (etaf-set-value state-ref (plist-put old key value)))))

(defun etaf-org-update-block (session id view)
  "Replace the rendered ETAF View of SESSION's named block ID with VIEW.
Passing nil for VIEW restores the block's normal rendering.  Signals
`etaf-org-error' when ID is not present in SESSION."
  (let* ((ht (plist-get session :id-slots))
         (slot (and (hash-table-p ht) (gethash id ht))))
    (unless slot
      (signal 'etaf-org-error (list (format "Unknown block id: %s" id))))
    (etaf-set-value (plist-get slot :override) view)
    session))

;;; ---------------------------------------------------------------------------
;;; Install & Session Lifecycle
;;; ---------------------------------------------------------------------------

(defun etaf-org--current-text (session)
  "Return the text SESSION currently shows, preferring an unsaved source buffer."
  (let* ((buffer (plist-get session :source-buffer))
         (file (plist-get session :file))
         (visiting (and (buffer-live-p buffer)
                        (buffer-local-value 'buffer-file-name buffer)
                        file
                        (equal (ignore-errors (file-truename
                                               (buffer-local-value 'buffer-file-name buffer)))
                               (ignore-errors (file-truename file))))))
    (cond
     ((and visiting (buffer-modified-p buffer))
      (with-current-buffer buffer
        (buffer-substring-no-properties (point-min) (point-max))))
     (file (etaf-org--read-source file))
     ((buffer-live-p buffer)
      (with-current-buffer buffer
        (buffer-substring-no-properties (point-min) (point-max))))
     (t (or (plist-get session :text) "")))))

(defun etaf-org--request-async-assets (session)
  "Kick off async background asset jobs for a mounted SESSION."
  (when (buffer-live-p (plist-get session :buffer))
    (etaf-org-typeset-request session)
    (etaf-org-qrcode-request session)
    (etaf-org-assets-request session)
    (etaf-org-cache-request-images session)))

(defun etaf-org--install (session contents &optional title live-p)
  "Parse CONTENTS and publish it as SESSION's document; return the document."
  (let* ((document (etaf-org--parse-text contents session live-p))
         (options (plist-get document :options))
         (file (plist-get session :file)))
    (plist-put session :text (unless file contents))
    (plist-put session :live-text contents)
    (plist-put session :todo-keywords (plist-get document :todo-keywords))
    (plist-put session :show-tags (plist-get options :tags))
    (plist-put session :features (plist-get document :features))
    (plist-put session :bibliography (plist-get document :bibliography))
    (plist-put session :abbreviations (plist-get document :abbreviations))
    (plist-put session :toc-depth-base
               (or (plist-get session :toc) (plist-get options :toc)))
    (plist-put session :modified
               (when (and file (file-exists-p file))
                 (format-time-string "更新于 %Y-%m-%d %H:%M"
                                     (file-attribute-modification-time
                                      (file-attributes file)))))
    (plist-put session :env-cache nil)
    (etaf-org-cache-warm-document document)
    (etaf-org--build-section-cells session document)
    (let ((keyed (etaf-org--keyed-document session document)))
      (etaf-batch
        (etaf-set-value (etaf-org--ref session :document) keyed)
        (etaf-set-value (etaf-org--ref session :title)
                        (or title (plist-get keyed :title)
                            (and file (file-name-base file))
                            "Org 文档"))
        (etaf-set-value (etaf-org--ref session :error) nil))
      (etaf-org--request-async-assets session)
      keyed)))

(cl-defun etaf-org-create (&key file text title theme flavor toc today
                                on-link on-media on-action
                                line-grid code-link
                                (link-hover t) (heading-underline t))
  "Create a headless Org session and return it.
FILE names an Org document to read; TEXT supplies the document directly.
TITLE overrides the document title; THEME selects `auto', `dark', `light' or
`sepia' (defaulting to `etaf-org-theme'); FLAVOR selects `etaf', `standard'
or a feature plist; TOC overrides `#+OPTIONS: toc' depth; TODAY injects
`(Y M D)' or `YYYY-MM-DD' for deterministic deadline overdue computation;
ON-LINK, ON-MEDIA and ON-ACTION intercept links, media and widget actions;
LINE-GRID controls line numbers/grid on code blocks; CODE-LINK intercepts
file:line jumps from code widgets; LINK-HOVER and HEADING-UNDERLINE default t."
  (etaf-org--load-user-nodes)
  (let* ((file (and file (expand-file-name file)))
         (contents (cond (text text)
                         (file (etaf-org--read-source file))
                         (t (signal 'etaf-org-error
                                    '("etaf-org-create needs :file or :text")))))
         (requested (or theme etaf-org-theme))
         (_ (unless (or (listp requested) (etaf-doc-theme-valid-p requested))
              (signal 'etaf-org-error
                      (list (format "Unknown org theme: %S" requested)))))
         (auto (memq requested '(auto native)))
         (session (list :file file
                        :text (unless file contents)
                        :live-text contents
                        :dir (if file (file-name-directory file) default-directory)
                        :flavor flavor
                        :today today
                        :toc toc
                        :on-link on-link
                        :on-media on-media
                        :on-action on-action
                        :line-grid line-grid
                        :code-link code-link
                        :link-hover (and link-hover t)
                        :heading-underline (and heading-underline t)
                        :document (etaf-ref nil :name 'org-document)
                        :title (etaf-ref (or title "") :name 'org-title)
                        :theme-mode (etaf-ref requested :name 'org-theme-mode)
                        :theme-source (etaf-ref (if auto 'frame 'palette)
                                                :name 'org-theme-source)
                        :theme (etaf-ref (if auto (etaf-appearance) requested)
                                         :name 'org-theme)
                        :width (etaf-ref 92 :name 'org-width)
                        :viewport-width (etaf-ref nil :name 'org-viewport-width)
                        :hidden (etaf-ref nil :name 'org-hidden)
                        :toc-visible (etaf-ref t :name 'org-toc)
                        :toc-open (etaf-ref nil :name 'org-toc-open)
                        :toc-buffer nil
                        :active-section (etaf-ref nil :name 'org-active-section)
                        :spoilers-revealed (etaf-ref nil :name 'org-spoilers)
                        :revealed-spoilers (etaf-ref nil :name 'org-revealed-spoilers)
                        :filter (etaf-ref nil :name 'org-filter)
                        :peek (etaf-ref nil :name 'org-peek)
                        :lightbox (etaf-ref nil :name 'org-lightbox)
                        :video-active (etaf-ref nil :name 'org-video-active)
                        :video-handles (make-hash-table :test #'equal)
                        :error (etaf-ref nil :name 'org-error-text)
                        :sections (make-hash-table :test #'equal)
                        :published (make-hash-table :test #'equal)
                        :id-slots (make-hash-table :test #'equal)
                        :slots-by-section (make-hash-table :test #'equal)
                        :assets (make-hash-table :test #'equal)
                        :assets-running (make-hash-table :test #'equal)
                        :active-jobs nil
                        :active-timers nil
                        :standalone nil
                        :buffer nil)))
    (etaf-org--install session contents title)
    session))

(defun etaf-org-state (session)
  "Return SESSION's state as a detached plist snapshot."
  (let* ((document (etaf-org--read session :document))
         (counts (copy-sequence (or (plist-get document :counts)
                                    (list :todo 0 :done 0 :deadline 0
                                          :overdue 0 :clock-minutes 0)))))
    (list :file (plist-get session :file)
          :title (etaf-org--read session :title)
          :author (plist-get document :author)
          :date (plist-get document :date)
          :keywords (copy-sequence (plist-get document :keywords))
          :filetags (copy-sequence (plist-get document :filetags))
          :flavor (plist-get document :flavor)
          :theme (etaf-org--read session :theme)
          :theme-mode (etaf-org--read session :theme-mode)
          :background (when (eq (etaf-org--read session :theme-source) 'palette)
                        'palette)
          :width (etaf-org--read session :width)
          :buffer (plist-get session :buffer)
          :outline (copy-tree (plist-get document :outline))
          :sections (length (plist-get document :outline))
          :blocks (plist-get document :blocks)
          :footnotes (mapcar (lambda (footnote) (plist-get footnote :label))
                             (plist-get document :footnotes))
          :citations (copy-sequence (plist-get document :citations))
          :filter (etaf-org--read session :filter)
          :spoilers-revealed (etaf-org--read session :spoilers-revealed)
          :degraded (or (plist-get document :degraded) 0)
          :counts counts
          :video-active (not (null (etaf-org--read session :video-active)))
          :lightbox (when-let* ((lb (etaf-org--read session :lightbox)))
                      (list :index (plist-get lb :index)
                            :count (length (plist-get lb :items))))
          :error (etaf-org--read session :error))))

(defun etaf-org--republish-theme (session)
  "Refresh palette-dependent assets on SESSION without re-parsing its source."
  (plist-put session :env-cache nil)
  (etaf-org--refresh-block-assets session)
  (when (buffer-live-p (plist-get session :buffer))
    (etaf-org-typeset-request session))
  session)

(defun etaf-org--republish (session)
  "Republish SESSION's current source (e.g. after style-rule change)."
  (plist-put session :env-cache nil)
  (when (or (plist-get session :buffer)
            (plist-get session :file)
            (plist-get session :text))
    (etaf-org--install session (etaf-org--current-text session)))
  session)

(defun etaf-org-refresh (session)
  "Re-read and re-parse SESSION's document and return SESSION.
Clears cached async L1 snapshots and typeset failures so explicit reloads
always pick up fresh VCS/backlinks/diagram output.  A read failure signals
`etaf-org-error' and leaves the published document untouched."
  (etaf-org-assets-clear-session session)
  (etaf-org-typeset-clear-failed)
  (etaf-org--install session (etaf-org--current-text session))
  session)

(defun etaf-org-set-theme (session theme)
  "Show SESSION with palette THEME (`auto', `dark', `light', `sepia' or family)."
  (unless (etaf-doc-theme-valid-p theme)
    (signal 'etaf-org-error
            (list (format "Unknown org theme: %S" theme))))
  (let ((face-p (memq theme '(auto native))))
    (etaf-batch
      (etaf-org--write session :theme-mode theme)
      (etaf-org--write session :theme
                       (if (eq theme 'auto) (etaf-appearance) theme))
      (etaf-org--write session :theme-source
                       (if face-p 'frame 'palette))))
  (etaf-org--republish-theme session)
  session)

(defun etaf-org-query-tasks (session &optional filter)
  "Return structured task/section rows from SESSION matching optional FILTER plist.
FILTER supports `:scope' (`file' or `workspace'), `:todo', `:tags', `:priority',
`:where', `:sort' (`deadline', `scheduled', `priority', `title') and `:limit'."
  (let* ((doc (etaf-org--read session :document))
         (res (etaf-org-assets--compute-org-query session doc (or filter nil))))
    (if (plist-get res :ok)
        (copy-tree (plist-get res :rows))
      nil)))

(defun etaf-org-cycle-theme (&optional session)
  "Cycle SESSION (or current preview) through `dark', `light', `sepia' and `auto'.
Return the new theme mode symbol."
  (declare (completion etaf-org--preview-command-p))
  (interactive)
  (let* ((implicit-p (null session))
         (session (or session
                      (etaf-app-state)
                      (user-error "Not an ETAF org preview buffer")))
         (order (append (mapcar #'car etaf-org-themes) '(auto)))
         (current (etaf-org--read session :theme-mode))
         (tail (cdr (memq current order)))
         (next (or (car tail) (car order))))
    (etaf-org-set-theme session next)
    (etaf-org--flush session)
    (when implicit-p
      (message "主题：%s" next))
    next))

(defun etaf-org-outline (session)
  "Return SESSION's outline as `(LEVEL TITLE ID TODO TAGS)' entries."
  (copy-tree (plist-get (etaf-org--read session :document) :outline)))

(defun etaf-org-show-toc (session show)
  "Show or hide SESSION's table of contents and return SESSION."
  (etaf-org--write session :toc-visible (and show t))
  session)

(defun etaf-org-show-hidden (session show)
  "Show or hide SESSION's hidden content and return SESSION."
  (etaf-org--write session :hidden (and show t))
  session)

(defun etaf-org-adjust-width (session delta)
  "Change SESSION's maximum reading measure by DELTA cells and return it."
  (let ((width (max etaf-org-width-min
                    (min etaf-org-width-max
                         (+ (etaf-org--read session :width) delta)))))
    (etaf-org--write session :width width)
    width))

;;; ---------------------------------------------------------------------------
;;; Navigation, Peek & Lightbox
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
            (when-let* ((position (etaf-host-ref-position runtime (car entry))))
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
    (intern (concat "etaf-org-toc-row-" id))))

(defun etaf-org--apply-outline-viewport (session id keep-viewport saved-line)
  "Position SESSION's outline window for section ID.
When KEEP-VIEWPORT is non-nil (user clicked inside the outline itself), keep
`window-start' pinned to 1-based line SAVED-LINE and only update `window-point'
onto the clicked row so the sidebar never jumps.  Otherwise (preview-driven
navigation), keep `window-start' untouched when ID is already visible and only
recenter when ID lies outside the outline viewport."
  (when-let* ((obuf (plist-get session :toc-buffer))
              ((buffer-live-p obuf))
              (ort (etaf-runtime-for-buffer obuf))
              ((etaf-runtime-mounted-p ort))
              (owin (get-buffer-window obuf t))
              ((window-live-p owin))
              (ref (etaf-org--toc-row-ref id))
              (pos (etaf-host-ref-position ort ref)))
    (with-current-buffer obuf
      (cond
       (keep-viewport
        (set-window-point owin pos)
        (when (and (integerp saved-line) (> saved-line 0))
          (let ((start-pos (save-excursion
                             (goto-char (point-min))
                             (forward-line (1- saved-line))
                             (point))))
            (set-window-start owin start-pos t))))
       ((pos-visible-in-window-p pos owin)
        (set-window-point owin pos))
       (t
        (set-window-point owin pos)
        (with-selected-window owin
          (goto-char pos)
          (recenter)))))))

(defun etaf-org--sync-outline-viewport (session id &optional keep-viewport)
  "Sync SESSION's open outline buffer to section ID.
Uses ID's static host ref so it is never stale inside an `etaf-batch', and
re-applies viewport pinning on `etaf-next-tick' after reactive paint settles."
  (when-let* ((obuf (plist-get session :toc-buffer))
              ((buffer-live-p obuf))
              (ort (etaf-runtime-for-buffer obuf))
              ((etaf-runtime-mounted-p ort)))
    (let* ((owin (get-buffer-window obuf t))
           (saved-line (and (window-live-p owin)
                            (with-current-buffer obuf
                              (line-number-at-pos (window-start owin))))))
      (etaf-org--apply-outline-viewport session id keep-viewport saved-line)
      (etaf-runtime-flush ort)
      (etaf-org--apply-outline-viewport session id keep-viewport saved-line)
      (etaf-next-tick
       (lambda ()
         (when (equal id (etaf-org--read session :active-section))
           (etaf-org--apply-outline-viewport
            session id keep-viewport saved-line)))))))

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
      (when (and runtime (etaf-runtime-mounted-p runtime)
                 ref (etaf-runtime-host-props-for runtime ref))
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

(defun etaf-org--open-url (url)
  "Open URL in the system browser."
  (browse-url url))

(defun etaf-org--open-file (path)
  "Open PATH with the operating system's default application."
  (let ((opener (pcase system-type
                  ('darwin "open")
                  ('gnu/linux "xdg-open")
                  (_ nil))))
    (if (and path opener (executable-find opener))
        (call-process opener nil 0 nil path)
      (find-file-other-window path))))

(defun etaf-org--video-or-file-p (path)
  "Return non-nil when PATH is a binary media/PDF file."
  (member (downcase (or (file-name-extension path) ""))
          (append etaf-org--video-extensions etaf-org--image-extensions '("pdf"))))

(defun etaf-org--gallery-video-playable-p ()
  "Return non-nil when `etaf-media-viewer' can decode videos."
  (or (and (fboundp 'etaf-video-available-p) (etaf-video-available-p))
      (and (executable-find "ffmpeg") t)))

(defun etaf-org--video-handle (session key)
  "Return a stable video player handle symbol for KEY in SESSION."
  (let ((table (plist-get session :video-handles)))
    (or (and (hash-table-p table) (gethash key table))
        (let ((sym (make-symbol "etaf-org-video")))
          (when (hash-table-p table) (puthash key sym table))
          sym))))

(defun etaf-org--collect-gallery-media (session)
  "Return gallery items `(:kind :src :caption :source-size :loop)' in SESSION."
  (let ((video-ok (etaf-org--gallery-video-playable-p))
        (items nil)
        (seen (make-hash-table :test #'equal)))
    (cl-labels
        ((add (media &optional caption)
           (when-let* ((path (plist-get media :path))
                       (kind (or (plist-get media :kind) 'image))
                       (ready (pcase kind
                                ('video (and video-ok
                                             (or (plist-get media :exists)
                                                 (etaf-doc-cache-http-url-p path))))
                                (_ (plist-get media :exists)))))
             (unless (gethash path seen)
               (puthash path t seen)
               (let ((size (when (and (plist-get media :width)
                                      (plist-get media :height))
                             (cons (plist-get media :width)
                                   (plist-get media :height)))))
                 (push (append
                        (list :kind kind
                              :src path
                              :caption (or (and (stringp caption)
                                                (not (string-empty-p caption))
                                                caption)
                                           (plist-get media :alt)
                                           (if (etaf-doc-cache-http-url-p path)
                                               path
                                             (file-name-nondirectory path))))
                        (when size (list :source-size size))
                        (when (eq kind 'animation) (list :loop t)))
                       items))))))
      (etaf-org--walk-published-blocks
       (etaf-org--read session :document)
       (lambda (block)
         (when-let* ((media (plist-get block :media)))
           (add media (plist-get block :caption)))
         (when-let* ((ic-media (plist-get block :image-card-media)))
           (add ic-media (or (plist-get (plist-get block :attrs) :title)
                             (plist-get (plist-get block :attrs) :caption))))
         (when (eq (plist-get block :type) 'table)
           (dolist (row (plist-get block :rows))
             (dolist (cell (plist-get row :cells))
               (dolist (node (plist-get cell :inlines))
                 (when-let* ((media (plist-get node :media)))
                   (add media (plist-get media :alt)))))))
         (when-let* ((pic (plist-get block :picture)))
           (unless (gethash pic seen)
             (puthash pic t seen)
             (let ((px (plist-get block :picture-pixels)))
               (push (append
                      (list :kind 'image
                            :src pic
                            :caption (or (plist-get block :caption)
                                         (file-name-nondirectory pic)))
                      (when px (list :source-size px)))
                     items)))))))
    (nreverse items)))

(defun etaf-org--open-lightbox (session path &optional caption kind loop-p start-position)
  "Open SESSION's floating `etaf-media-viewer' at media PATH.
Supports `image', `animation', `audio' and playable local or remote `video'.
Optional START-POSITION seconds resumes video/audio playback seamlessly.
Clears any active inline video before launching the floating viewer."
  (let* ((buf (plist-get session :buffer))
         (win (and (buffer-live-p buf) (get-buffer-window buf t)))
         (frame (and (window-live-p win) (window-frame win)))
         (use-lb (pcase etaf-org-media-lightbox
                   ('t t)
                   ('auto (plist-get (etaf-display-capabilities frame) :pixels))
                   (_ nil)))
         (probe (and (stringp path) (etaf-media-probe path :kind kind)))
         (eff-kind (or kind (and probe (plist-get probe :kind)) 'image))
         (can-open (and use-lb (buffer-live-p buf) (stringp path)
                        (pcase eff-kind
                          ('video (and (etaf-org--gallery-video-playable-p)
                                       (or (file-readable-p path)
                                           (etaf-doc-cache-http-url-p path))))
                          ('audio (or (file-readable-p path)
                                      (etaf-doc-cache-http-url-p path)))
                          (_ (file-readable-p path))))))
    (when can-open
      (when-let* ((vref (etaf-org--ref session :video-active)))
        (when (etaf-value vref) (etaf-set-value vref nil)))
      (let* ((items (etaf-org--collect-gallery-media session))
             (size (when (and probe (plist-get probe :width) (plist-get probe :height))
                     (cons (plist-get probe :width) (plist-get probe :height))))
             (dur (and probe (plist-get probe :duration)))
             (idx (or (cl-position path items
                                   :key (lambda (it) (plist-get it :src))
                                   :test #'equal)
                      (progn
                        (setq items
                              (append items
                                      (list (append
                                             (list :kind eff-kind
                                                   :src path
                                                   :caption (or caption
                                                                (if (etaf-doc-cache-http-url-p path)
                                                                    path
                                                                  (file-name-nondirectory path))))
                                             (when size (list :source-size size))
                                             (when dur (list :duration dur))
                                             (when (or loop-p (eq eff-kind 'animation))
                                               (list :loop t))))))
                        (1- (length items))))))
        (etaf-org--write session :lightbox
                         (append (list :items items :index idx)
                                 (when (and (numberp start-position) (> start-position 0))
                                   (list :start-position (float start-position)))))
        t))))

(defun etaf-org--activate-media (session kind path &optional caption loop-p start-position)
  "Handle media activation for KIND (`image'/`animation'/`video'/`audio') at PATH."
  (let ((cb (plist-get session :on-media)))
    (unless (and (functionp cb) (funcall cb kind path))
      (if (etaf-org--open-lightbox session path caption kind loop-p start-position)
          t
        (if (etaf-doc-cache-http-url-p path)
            (etaf-org--open-url path)
          (etaf-org--open-file path))))))

(defun etaf-org--section-by-title (session title)
  "Return SESSION's section id whose plain title matches TITLE."
  (cl-loop for entry in (etaf-org-outline session)
           when (equal (nth 1 entry) title)
           return (nth 2 entry)))

(defun etaf-org--find-id-in-workspace (session id)
  "Search SESSION's current document, workspace `.org' files and `org-id' for ID."
  (let* ((doc (etaf-org--read session :document))
         (file-id (cdr (assoc-string "ID" (plist-get doc :file-properties) t)))
         (local (if (equal file-id id)
                    'top
                  (cl-block found
                    (etaf-org--walk-sections
                     (plist-get doc :sections)
                     (lambda (sec)
                       (when (equal (cdr (assoc-string "ID" (etaf-org-section-properties sec) t)) id)
                         (cl-return-from found (etaf-org-section-id sec)))))))))
    (cond
     ((eq local 'top) (cons 'top nil))
     (local (cons 'local local))
     (t
      (or (when (and etaf-org-allow-local-read (plist-get session :dir))
            (let* ((root (etaf-org-assets--workspace-root session))
                   (needle (format ":ID:[ \t]+%s[ \t]*$" (regexp-quote id)))
                   (hit nil))
              (cl-block ws
                (dolist (f (etaf-org-assets--collect-org-files root 60))
                  (when (file-readable-p f)
                    (with-temp-buffer
                      (insert-file-contents f nil 0 etaf-org-assets--max-file-bytes)
                      (goto-char (point-min))
                      (let ((case-fold-search t))
                        (when (re-search-forward needle nil t)
                          (setq hit (cons 'file (cons f (line-number-at-pos))))
                          (cl-return-from ws hit)))))))
              hit))
          (when (fboundp 'org-id-find)
            (when-let* ((hit (ignore-errors (org-id-find id))))
              (cons 'file-pos hit))))))))

(defun etaf-org--find-roam-or-denote (session kind target)
  "Locate workspace Org file matching `roam:' title/alias or `denote:' ID."
  (when etaf-org-allow-local-read
    (let* ((root (etaf-org-assets--workspace-root session))
           (key (string-trim (if (eq kind 'roam) (substring target 5) (substring target 7))))
           (lkey (downcase key))
           (files (etaf-org-assets--collect-org-files root 80)))
      (if (eq kind 'denote)
          (cl-find-if (lambda (f) (string-prefix-p key (file-name-nondirectory f))) files)
        (or (cl-find-if (lambda (f) (equal (downcase (file-name-base f)) lkey)) files)
            (cl-block roam-hit
              (dolist (f files)
                (when (file-readable-p f)
                  (with-temp-buffer
                    (insert-file-contents f nil 0 4096)
                    (goto-char (point-min))
                    (let ((case-fold-search t))
                      (when (or (re-search-forward
                                 (format "^#\\+TITLE:[ \t]*%s[ \t]*$" (regexp-quote key)) nil t)
                                (re-search-forward
                                 (format ":ROAM_ALIASES:.*%s" (regexp-quote key)) nil t))
                        (cl-return-from roam-hit f))))))))))))

(defun etaf-org--open-file-search (session path search)
  "Open PATH and jump to optional SEARCH (`#id', `*Heading', line or text)."
  (cond
   ((and (string-match-p "\\.org\\'" path) (file-readable-p path))
    (if (and search
             (equal (ignore-errors (file-truename path))
                    (ignore-errors (file-truename (or (plist-get session :file) "")))))
        (cond
         ((string-match-p "\\`[0-9]+\\'" search)
          (when-let* ((pos (etaf-org--position-for-source-line session (string-to-number search)))
                      (buf (etaf-org--buffer session)))
            (with-current-buffer buf (goto-char pos))))
         ((string-prefix-p "#" search)
          (etaf-org--open-target session search))
         ((string-prefix-p "*" search)
          (etaf-org--open-target session search))
         (t
          (or (etaf-org--jump-target session search)
              (etaf-org--open-target session (concat "*" search)))))
      (if (fboundp 'etaf-org-open)
          (let ((buf (etaf-org-open path)))
            (when (and search (buffer-live-p buf))
              (with-current-buffer buf
                (when-let* ((s (etaf-app-state buf)))
                  (etaf-org--open-file-search s path search)))))
        (find-file-other-window path))))
   (t
    (let ((buf (find-file-other-window path)))
      (when (and search (buffer-live-p buf))
        (with-current-buffer buf
          (cond
           ((string-match-p "\\`[0-9]+\\'" search)
            (goto-char (point-min))
            (forward-line (max 0 (1- (string-to-number search)))))
           (t
            (goto-char (point-min))
            (search-forward search nil t)))))))))

(defun etaf-org--open-target (session target)
  "Act on link TARGET in SESSION."
  (let ((cb (plist-get session :on-link)))
    (unless (and (functionp cb) (funcall cb target))
      (let* ((kind (etaf-org--link-kind target))
             (dir (plist-get session :dir)))
        (pcase kind
          ((or 'url 'mail) (etaf-org--open-url target))
          ('doi
           (let ((doi (string-trim (substring target 4))))
             (etaf-org--open-url (concat "https://doi.org/" doi))))
          ('headline
           (let ((title (string-trim (substring target 1))))
             (if-let* ((id (etaf-org--section-by-title session title)))
                 (progn (etaf-org--reveal id session)
                        (etaf-org--flush session)
                        (etaf-org--locate-id session id))
               (message "No heading named %s" title))))
          ('custom-id
           (let ((id (substring target 1)))
             (if (etaf-org--fold-cell session id)
                 (progn (etaf-org--reveal id session)
                        (etaf-org--flush session)
                        (etaf-org--locate-id session id))
               (message "No section with CUSTOM_ID %s" id))))
          ('id
           (let* ((uid (substring target 3))
                  (hit (etaf-org--find-id-in-workspace session uid)))
             (pcase (car hit)
               ('top
                (when-let* ((buf (etaf-org--buffer session)))
                  (with-current-buffer buf (goto-char (point-min)))))
               ('local
                (etaf-org--reveal (cdr hit) session)
                (etaf-org--flush session)
                (etaf-org--locate-id session (cdr hit)))
               ('file
                (let ((fpath (car (cdr hit)))
                      (lno (cdr (cdr hit))))
                  (etaf-org--open-file-search session fpath (and lno (number-to-string lno)))))
               ('file-pos
                (let ((buf (find-file-other-window (car (cdr hit)))))
                  (when (and (buffer-live-p buf) (integerp (cdr (cdr hit))))
                    (with-current-buffer buf
                      (goto-char (min (point-max) (cdr (cdr hit))))))))
               (_ (message "Unknown Org id: %s" target)))))
          ((or 'roam 'denote)
           (if-let* ((found (etaf-org--find-roam-or-denote session kind target)))
               (if (fboundp 'etaf-org-open)
                   (etaf-org-open found)
                 (find-file-other-window found))
             (if-let* ((local-id (and (eq kind 'roam)
                                      (etaf-org--section-by-title session (substring target 5)))))
                 (progn (etaf-org--reveal local-id session)
                        (etaf-org--flush session)
                        (etaf-org--locate-id session local-id))
               (message "Target not found: %s" target))))
          ('info
           (let ((node (substring target 5)))
             (if (fboundp 'info) (info node) (message "info: %s" node))))
          ('help
           (let ((sym (intern-soft (substring target 5))))
             (if sym (describe-symbol sym) (message "Unknown symbol: %s" target))))
          ((or 'file 'other 'fuzzy 'attachment)
           (let* ((raw (if (string-prefix-p "file:" target) (substring target 5) target))
                  (parts (split-string raw "::"))
                  (path (etaf-org--link-file target dir))
                  (search (cadr parts)))
             (cond
              ;; Fuzzy in-document target (`<<target>>', `#+NAME:', or heading title).
              ((and (memq kind '(other fuzzy)) (not (and path (file-exists-p path))))
               (cond
                ((etaf-org--jump-target session target) t)
                ((when-let* ((id (etaf-org--section-by-title session target)))
                   (etaf-org--reveal id session)
                   (etaf-org--flush session)
                   (etaf-org--locate-id session id)))
                (t (message "Target not found: %s" target))))
              ((and path (string-match-p "\\.org\\'" path) (file-readable-p path))
               (etaf-org--open-file-search session path search))
              ((and path (file-exists-p path)
                    (member (downcase (or (file-name-extension path) ""))
                            etaf-org--image-extensions))
               (etaf-org--activate-media session 'image path))
              ((and path (file-exists-p path)
                    (member (downcase (or (file-name-extension path) ""))
                            etaf-org--audio-extensions))
               (etaf-org--activate-media session 'audio path))
              ((and path (file-exists-p path) (etaf-org--video-or-file-p path))
               (etaf-org--activate-media session 'video path))
              ((and path (file-exists-p path))
               (etaf-org--open-file-search session path search))
              ((and path (etaf-org--remote-url-p path))
               (browse-url path))
              (t (message "Target not found: %s" target)))))
          (_ (message "This link type cannot be activated: %s" target)))))))

(defun etaf-org--jump-footnote (session label)
  "Move point to footnote LABEL in SESSION's buffer, saving return position."
  (let* ((document (etaf-org--read session :document))
         (entry (cl-find label (plist-get document :footnotes)
                         :key (lambda (footnote) (plist-get footnote :label))
                         :test #'equal))
         (buffer (etaf-org--buffer session))
         (runtime (etaf-org--runtime session))
         (ref (etaf-org--footnote-ref label)))
    (if (and entry (buffer-live-p buffer))
        (with-current-buffer buffer
          (plist-put session :footnote-return (point))
          (push-mark (point) t)
          (let ((pos (and runtime ref (etaf-host-ref-position runtime ref))))
            (if pos
                (progn
                  (goto-char pos)
                  (beginning-of-line))
              (goto-char (point-max))
              (when (search-backward (format "[%d]" (plist-get entry :number)) nil t)
                (beginning-of-line)))
            (when-let* ((window (get-buffer-window buffer t)))
              (set-window-point window (point))
              (with-selected-window window (recenter 0)))))
      (message "Footnote %s not found" label))))

(defun etaf-org--return-from-footnote (session _label)
  "Jump back to the reference point saved before visiting a footnote."
  (let ((pos (plist-get session :footnote-return))
        (buffer (etaf-org--buffer session)))
    (when (and (integerp pos) (buffer-live-p buffer))
      (with-current-buffer buffer
        (goto-char (min pos (point-max)))
        (when-let* ((window (get-buffer-window buffer t)))
          (with-selected-window window (recenter)))))))

(defun etaf-org--jump-target (session name)
  "Move point to SESSION's target NAME (`<<target>>' or `#+NAME:') and recenter."
  (let* ((document (etaf-org--read session :document))
         (targets (plist-get document :targets))
         (section (and (hash-table-p targets) (gethash name targets)))
         (id (and section (etaf-org-section-id section))))
    (when id
      (etaf-org--reveal id session)
      (etaf-org--flush session)
      (etaf-org--locate-id session id))))

(defun etaf-org--peek-citation (session key)
  "Show in-buffer peek card for citation KEY in SESSION."
  (let* ((bib (plist-get session :bibliography))
         (entry (and (hash-table-p bib) (gethash key bib)))
         (body (if entry
                   (string-join
                    (delq nil
                          (list (when-let* ((t0 (plist-get entry :title))) (format "标题：%s" t0))
                                (when-let* ((a0 (plist-get entry :author))) (format "作者：%s" a0))
                                (when-let* ((y0 (plist-get entry :year))) (format "年份：%s" y0))
                                (when-let* ((d0 (plist-get entry :doi))) (format "DOI：%s" d0))))
                    "\n")
                 (format "引用键 @%s（未在本地参考文献库中找到条目）" key))))
    (etaf-org--write session :peek
                     (list :key (concat "cite:" key)
                           :kind "参考文献" :title (concat "@" key) :body body))))

(defun etaf-org--peek-symbol (session name)
  "Show in-buffer peek card for Emacs symbol NAME in SESSION."
  (let* ((data (etaf-org-assets-compute-symbol (list :name name)))
         (body (if (plist-get data :ok)
                   (concat (format "类型：%s" (plist-get data :kind))
                           (when (plist-get data :signature)
                             (format "\n签名：%s" (plist-get data :signature)))
                           (when (plist-get data :doc)
                             (format "\n\n%s" (plist-get data :doc))))
                 (or (plist-get data :error) (format "未找到符号：%s" name)))))
    (etaf-org--write session :peek
                     (list :key (concat "sym:" name)
                           :kind "符号" :title name :body body
                           :target (concat "help:" name)))))

(defun etaf-org--section-excerpt (sec &optional max-chars)
  "Return a plain-text excerpt of SECTION's body capped at MAX-CHARS."
  (let ((cap (or max-chars 380))
        (parts nil))
    (dolist (b (etaf-org-section-body sec))
      (let ((txt (cond
                  ((plist-get b :inlines)
                   (etaf-org-inline-plain-text (plist-get b :inlines)))
                  ((stringp (plist-get b :text))
                   (plist-get b :text))
                  (t nil))))
        (when (and (stringp txt) (not (string-blank-p txt)))
          (push (string-trim txt) parts))))
    (let ((joined (string-join (nreverse parts) "\n\n")))
      (if (> (length joined) cap)
          (concat (substring joined 0 cap) "…")
        joined))))

(defun etaf-org--peek-at-point (session)
  "Open or toggle floating peek dialog for link/footnote/citation at point."
  (let* ((buffer (etaf-org--buffer session))
         (runtime (etaf-org--runtime session))
         (current (etaf-org--read session :peek))
         (target nil))
    (when (and (buffer-live-p buffer) runtime)
      (with-current-buffer buffer
        (let ((pt (point))
              (lbol (line-beginning-position))
              (leol (line-end-position))
              (best-dist most-positive-fixnum))
          (dolist (entry (etaf-runtime-host-props-entries runtime))
            (when-let* ((attrs (plist-get (cdr entry) :attributes))
                        (dt (cdr (assq 'target attrs)))
                        (pos (etaf-host-ref-position runtime (car entry))))
              (when (and (>= pos lbol) (<= pos leol) (<= pos pt))
                (let ((dist (- pt pos)))
                  (when (and (<= dist 48) (< dist best-dist))
                    (setq best-dist dist target dt)))))))))
    (cond
     ((and target current (equal (plist-get current :key) target))
      (etaf-org--write session :peek nil))
     ((null target)
      (if current
          (etaf-org--write session :peek nil)
        (message "光标处没有可速览的链接、脚注或引用")))
     ((string-prefix-p "cite:" target)
      (etaf-org--peek-citation session (substring target 5)))
     ((string-prefix-p "sym:" target)
      (etaf-org--peek-symbol session (substring target 4)))
     ((string-prefix-p "fn:" target)
      (let* ((label (substring target 3))
             (doc (etaf-org--read session :document))
             (fn (cl-find label (plist-get doc :footnotes)
                          :key (lambda (f) (plist-get f :label)) :test #'equal))
             (txt (cond
                   ((plist-get fn :inlines)
                    (etaf-org-inline-plain-text (plist-get fn :inlines)))
                   ((plist-get fn :blocks)
                    (mapconcat (lambda (b)
                                 (or (and (plist-get b :inlines)
                                          (etaf-org-inline-plain-text (plist-get b :inlines)))
                                     (plist-get b :text) ""))
                               (plist-get fn :blocks) "\n\n"))
                   (t "（无定义）"))))
        (etaf-org--write session :peek
                         (list :key target :kind "脚注" :title (format "[%s]" label) :body txt))))
     ((string-prefix-p "target:" target)
      (let* ((name (substring target 7))
             (doc (etaf-org--read session :document))
             (sec (and (hash-table-p (plist-get doc :targets))
                       (gethash name (plist-get doc :targets)))))
        (etaf-org--write session :peek
                         (list :key target :kind "目标" :title name
                               :body (if sec
                                         (concat (format "位于章节：%s" (etaf-org-section-title-plain sec))
                                                 (let ((ex (etaf-org--section-excerpt sec 280)))
                                                   (if (string-empty-p ex) "" (concat "\n\n" ex))))
                                       "文档内锚点")
                               :target name))))
     (t
      (let* ((kind (etaf-org--link-kind target))
             (sec (pcase kind
                    ('headline
                     (when-let* ((id (etaf-org--section-by-title session (substring target 1))))
                       (etaf-org--section-by-id session id)))
                    ('custom-id
                     (etaf-org--section-by-id session (substring target 1)))
                    ('id
                     (let ((hit (etaf-org--find-id-in-workspace session (substring target 3))))
                       (when (eq (car hit) 'local)
                         (etaf-org--section-by-id session (cdr hit)))))
                    ((or 'other 'fuzzy)
                     (or (when-let* ((id (etaf-org--section-by-title session target)))
                           (etaf-org--section-by-id session id))
                         (let ((doc (etaf-org--read session :document)))
                           (and (hash-table-p (plist-get doc :targets))
                                (gethash target (plist-get doc :targets))))))
                    (_ nil)))
             (file-excerpt
              (when (and (null sec) etaf-org-allow-local-read
                         (memq kind '(file other fuzzy attachment)))
                (let* ((raw (if (string-prefix-p "file:" target) (substring target 5) target))
                       (file-part (car (split-string raw "::")))
                       (safe (etaf-org-assets--safe-path session file-part)))
                  (when (and safe (file-readable-p safe) (not (file-directory-p safe)))
                    (with-temp-buffer
                      (insert-file-contents safe nil 0 1200)
                      (let* ((lines (split-string (buffer-string) "\n"))
                             (head (seq-take lines (min 12 (length lines)))))
                        (concat (string-join head "\n")
                                (when (> (length lines) 12) "\n…"))))))))
             (body (cond
                    (sec
                     (let ((ex (etaf-org--section-excerpt sec 360)))
                       (concat (format "章节：%s" (etaf-org-section-title-plain sec))
                               (if (string-empty-p ex) "" (concat "\n\n" ex)))))
                    (file-excerpt file-excerpt)
                    ((eq kind 'url) (format "外部链接：%s" target))
                    ((eq kind 'doi) (format "DOI：https://doi.org/%s" (substring target 4)))
                    ((eq kind 'headline) (format "文档标题跳转：%s" (substring target 1)))
                    ((eq kind 'custom-id) (format "CUSTOM_ID 锚点：%s" (substring target 1)))
                    (t (format "链接目标：%s" target)))))
        (etaf-org--write session :peek
                         (list :key target :kind (if sec "章节速览" "链接")
                               :title (if sec (etaf-org-section-title-plain sec) target)
                               :body body :target target)))))))

;;; ---------------------------------------------------------------------------
;;; Rendering environment
;;; ---------------------------------------------------------------------------

(defun etaf-org--display-frame (session)
  "Return the frame showing SESSION, or nil."
  (let ((buffer (plist-get session :buffer)))
    (when (buffer-live-p buffer)
      (when-let* ((window (get-buffer-window buffer t)))
        (window-frame window)))))

(defun etaf-org--page-background (session)
  "Return the page background SESSION paints, or nil for frame-derived `auto'."
  (when (eq (etaf-org--read session :theme-source) 'palette)
    (etaf-org-color :bg (etaf-org--session-palette session))))

(defun etaf-org--session-palette (session)
  "Return SESSION's palette alist."
  (let ((frame (etaf-org--display-frame session)))
    (if (eq (etaf-org--read session :theme-source) 'palette)
        (etaf-doc-theme-resolve
         (etaf-org--read session :theme) 'etaf-org frame 'etaf-org-error)
      (etaf-doc-theme-resolve 'auto 'etaf-org frame 'etaf-org-error))))

(defun etaf-org--toc-depth (session)
  "Return SESSION's table of contents depth, or nil when hidden."
  (let ((depth (plist-get session :toc-depth-base)))
    (when (and depth (etaf-org--read session :toc-visible))
      depth)))

(defun etaf-org--env-inputs (session)
  "Return the inputs SESSION's rendering environment depends on."
  (list :theme (etaf-org--read session :theme)
        :theme-source (etaf-org--read session :theme-source)
        :appearance (etaf-appearance)
        :frame (etaf-org--display-frame session)
        :width (etaf-org--read session :width)
        :viewport-width (etaf-org--read session :viewport-width)
        :hidden (etaf-org--read session :hidden)
        :toc-visible (etaf-org--read session :toc-visible)
        :spoilers-revealed (etaf-org--read session :spoilers-revealed)
        :revealed-spoilers (etaf-org--read session :revealed-spoilers)
        :filter (etaf-org--read session :filter)
        :title (etaf-org--read session :title)
        :todo-keywords (plist-get session :todo-keywords)
        :show-tags (plist-get session :show-tags)
        :toc-depth (plist-get session :toc-depth-base)
        :features (plist-get session :features)
        :modified (plist-get session :modified)
        :link-hover (plist-get session :link-hover)
        :line-grid (plist-get session :line-grid)
        :styles-revision etaf-org--styles-revision))

(defun etaf-org--build-env (session)
  "Build SESSION's rendering environment from its current inputs."
  (list :session session
        :document (etaf-org--read session :document)
        :theme (etaf-org--read session :theme)
        :palette (etaf-org--session-palette session)
        :width (etaf-org--read session :width)
        :viewport-width (etaf-org--read session :viewport-width)
        :background (etaf-org--page-background session)
        :base-pixels (etaf-org--base-pixels)
        :image-max-rows etaf-org-image-max-height
        :todo-keywords (plist-get session :todo-keywords)
        :show-tags (plist-get session :show-tags)
        :features (plist-get session :features)
        :bibliography (plist-get session :bibliography)
        :abbreviations (plist-get session :abbreviations)
        :link-hover (plist-get session :link-hover)
        :line-grid (plist-get session :line-grid)
        :code-link (plist-get session :code-link)
        :heading-underline (plist-get session :heading-underline)
        :toc-depth (etaf-org--toc-depth session)
        :spoilers-revealed (etaf-org--read session :spoilers-revealed)
        :revealed-spoilers (etaf-org--read session :revealed-spoilers)
        :filter (etaf-org--read session :filter)
        :video-active-ref (etaf-org--ref session :video-active)
        :video-handle (lambda (key) (etaf-org--video-handle session key))
        :hidden (etaf-org--read session :hidden)
        :hidden-ref (etaf-org--ref session :hidden)
        :fold-ref (lambda (id) (etaf-org--fold-cell session id))
        :fallback-title (etaf-org--read session :title)
        :modified (plist-get session :modified)
        :actions (list :toggle (lambda (id) (etaf-org--toggle-fold session id))
                       :locate (lambda (id)
                                 (etaf-org--reveal id session)
                                 (etaf-org--flush session)
                                 (etaf-org--locate-id session id))
                       :open (lambda (target) (etaf-org--open-target session target))
                       :open-file (lambda (path) (etaf-org--open-file path))
                       :open-code-link (lambda (path &optional line)
                                         (let ((cb (plist-get session :code-link)))
                                           (unless (and (functionp cb) (funcall cb path line))
                                             (etaf-org--open-file-search
                                              session path (and line (number-to-string line))))))
                       :footnote (lambda (label) (etaf-org--jump-footnote session label))
                       :target (lambda (name) (etaf-org--jump-target session name))
                       :toggle-spoilers (lambda ()
                                          (etaf-org--write
                                           session :spoilers-revealed
                                           (not (etaf-org--read session :spoilers-revealed))))
                       :toggle-spoiler (lambda (skey)
                                         (let ((cur (copy-sequence
                                                     (or (etaf-org--read session :revealed-spoilers)
                                                         nil))))
                                           (etaf-org--write
                                            session :revealed-spoilers
                                            (if (member skey cur)
                                                (delete skey cur)
                                              (cons skey cur)))))
                       :hidden (lambda ()
                                 (etaf-org-show-hidden
                                  session
                                  (not (etaf-org--read session :hidden)))))))

(defun etaf-org--env (session)
  "Return SESSION's rendering environment, cached until inputs change."
  (let* ((inputs (etaf-org--env-inputs session))
         (cached (plist-get session :env-cache)))
    (if (equal (car cached) inputs)
        (cdr cached)
      (let ((env (etaf-org--build-env session)))
        (plist-put session :env-cache (cons inputs env))
        env))))

(provide 'etaf-org-model)
;;; etaf-org-model.el ends here
