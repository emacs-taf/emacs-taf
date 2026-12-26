;;; etaf-org-model.el --- Session state, keyed publishing, lifecycle and rendering env -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal session model module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-ui)
(require 'etaf-org-cache)
(require 'etaf-org-theme)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-derive)
(require 'etaf-org-state)
(require 'etaf-org-assets)
(require 'etaf-org-typeset)
(require 'etaf-org-qrcode)
(require 'etaf-org-model-nav)
(require 'etaf-org-model-media)
(require 'etaf-org-model-links)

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
                        (let ((b-true (etaf-org--safe-truename
                                       (buffer-local-value 'buffer-file-name buffer)))
                              (f-true (etaf-org--safe-truename file)))
                          (and b-true f-true (equal b-true f-true))))))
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
    (etaf-org--warm-workspace-link-index session)
    (etaf-org-typeset-request
     session (etaf-org--env session) #'etaf-org--refresh-block-assets)
    (etaf-org-qrcode-request session #'etaf-org--refresh-block-assets)
    (etaf-org-assets-request session)
    (etaf-org-cache-request-images session #'etaf-org--refresh-block-assets)))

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
         (session (list :session-kind 'etaf-org
                        :file file
                        :text (unless file contents)
                        :live-text contents
                        :dir (if file (file-name-directory file) default-directory)
                        :flavor flavor
                        :today today
                        :toc toc
                        :on-link on-link
                        :on-media on-media
                        :on-action on-action
                        :on-refresh #'etaf-org-refresh
                        :on-refresh-assets #'etaf-org--refresh-block-assets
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

(defun etaf-org--resolve-session (&optional session)
  "Resolve SESSION from a session plist, preview buffer/name, or current."
  (cond
   ((etaf-org--session-p session) session)
   ((or (null session) (bufferp session) (stringp session))
    (let* ((buf (cond ((null session) (current-buffer))
                      ((bufferp session) session)
                      (t (get-buffer session))))
           (st (and (buffer-live-p buf) (etaf-app-state buf))))
      (if (etaf-org--session-p st)
          st
        (signal 'etaf-org-error
                (list (format "Not an ETAF org session or preview buffer: %S" session))))))
   (t (signal 'etaf-org-error (list (format "Invalid ETAF org session: %S" session))))))

(defun etaf-org-state (&optional session)
  "Return SESSION's (or current preview buffer's) state as a detached plist."
  (let* ((session (etaf-org--resolve-session session))
         (document (etaf-org--read session :document))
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
    (etaf-org-typeset-request
     session (etaf-org--env session) #'etaf-org--refresh-block-assets))
  session)

(defun etaf-org--republish (session)
  "Republish SESSION's current source (e.g. after style-rule change)."
  (plist-put session :env-cache nil)
  (when (or (plist-get session :buffer)
            (plist-get session :file)
            (plist-get session :text))
    (etaf-org--install session (etaf-org--current-text session)))
  session)

(defun etaf-org-refresh (&optional session)
  "Re-read and re-parse SESSION's document and return SESSION.
Clears cached async L1 snapshots and typeset failures so explicit reloads
always pick up fresh VCS/backlinks/diagram output.  A read failure signals
`etaf-org-error' and leaves the published document untouched."
  (let ((session (etaf-org--resolve-session session)))
    (etaf-org-assets-clear-session session)
    (etaf-org-typeset-clear-failed)
    (etaf-org--install session (etaf-org--current-text session))
    session))

(defun etaf-org-set-theme (session theme)
  "Show SESSION (or preview buffer) with palette THEME (`auto', `dark', etc.)."
  (let ((session (etaf-org--resolve-session session)))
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
    (when (buffer-live-p (plist-get session :buffer))
      (etaf-org--flush session))
    session))

(defun etaf-org-query-tasks (session &optional filter)
  "Return structured task/section rows from SESSION matching optional FILTER plist.
FILTER supports `:scope' (`file' or `workspace'), `:todo', `:tags', `:priority',
`:where', `:sort' (`deadline', `scheduled', `priority', `title') and `:limit'."
  (let* ((session (etaf-org--resolve-session session))
         (doc (etaf-org--read session :document))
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

(defun etaf-org--display-frame (session)
  "Return the frame showing SESSION, or nil."
  (let ((buffer (plist-get session :buffer)))
    (when (buffer-live-p buffer)
      (when-let* ((window (get-buffer-window buffer t)))
        (window-frame window)))))

(defun etaf-org--page-background (session)
  "Return the page background SESSION paints, or nil for frame-derived `auto'."
  (when (eq (etaf-org--read session :theme-source) 'palette)
    (etaf-doc-theme-color (etaf-org--session-palette session) :bg)))

(defun etaf-org--session-palette (session)
  "Return SESSION's normalized palette alist."
  (let ((frame (etaf-org--display-frame session)))
    (etaf-doc-theme-palette
     (if (eq (etaf-org--read session :theme-source) 'palette)
         (etaf-doc-theme-resolve
          (etaf-org--read session :theme) 'etaf-org frame 'etaf-org-error)
       (etaf-doc-theme-resolve 'auto 'etaf-org frame 'etaf-org-error)))))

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
                       :activate-media (lambda (kind path &optional caption loop-p)
                                         (etaf-org--activate-media
                                          session kind path caption loop-p))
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
