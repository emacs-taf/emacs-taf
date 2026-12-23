;;; etaf-md-model.el --- Session state for etaf-md -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reactive session model of the markdown previewer.  A session is a plist of
;; reactive refs owning the parsed document, theme mode, reading width and
;; rendering environments.  Parsing, incremental splicing and navigation live
;; in `etaf-md-parse', `etaf-md-splice' and `etaf-md-nav'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-doc)
(require 'etaf-md-cache)
(require 'etaf-md-theme)
(require 'etaf-md-assets)
(require 'etaf-md-parse)
(require 'etaf-md-splice)
(require 'etaf-md-nav)
(require 'etaf-md-views)

(declare-function etaf-md--block-state-ref "etaf-md-env" (session identity))
(declare-function etaf-md--current-session "etaf-md-app" ())
(declare-function etaf-md--preview-command-p "etaf-md-app" (symbol buffer))
(declare-function etaf-md--render-code-block "etaf-md-typeset" (block env))
(declare-function etaf-md--render-math "etaf-md-typeset" (block env))
(declare-function etaf-md-typeset-request "etaf-md-typeset" (session))
(declare-function etaf-md-qrcode-request "etaf-md-qrcode" (session))

(defcustom etaf-md-width-min 40
  "Narrowest reading measure, in character cells.
`etaf-md-adjust-width' clamps its result to this value."
  :type 'integer
  :group 'etaf-md)

(defcustom etaf-md-width-max 96
  "Widest reading measure, in character cells.
A window wider than this measure keeps the measure and centers the column."
  :type 'integer
  :group 'etaf-md)

(defcustom etaf-md-toc-side 'left
  "Side of the frame where the `*ETAF Outline*' TOC side window opens."
  :type '(choice (const :tag "Left" left)
                 (const :tag "Right" right))
  :group 'etaf-md)

(defcustom etaf-md-toc-width 28
  "Width of the `*ETAF Outline*' TOC side window, in character cells."
  :type 'integer
  :group 'etaf-md)

(defconst etaf-md--toc-width-min 18
  "Narrowest width of the TOC side window, in character cells.")

(defconst etaf-md--toc-width-max 52
  "Widest width of the TOC side window, in character cells.")

(defun etaf-md--clamp-toc-width (width)
  "Clamp TOC side-window WIDTH to valid sidebar columns."
  (etaf-doc-outline-clamp-width
   width etaf-md--toc-width-min etaf-md--toc-width-max etaf-md-toc-width))

;;; ---------------------------------------------------------------------------
;;; Refs & canonical source helpers
;;; ---------------------------------------------------------------------------

(defun etaf-md--ref (session key)
  "Return SESSION's reactive source named KEY."
  (plist-get session key))

(defun etaf-md--read (session key)
  "Return SESSION's current value for KEY, tracked while rendering."
  (etaf-value (etaf-md--ref session key)))

(defun etaf-md--write (session key value)
  "Publish VALUE as SESSION's new value for KEY; return VALUE."
  (let ((ref (etaf-md--ref session key)))
    (unless (equal (etaf-value ref) value)
      (etaf-set-value ref value))
    value))

(defun etaf-md--canonical-file (file)
  "Return the canonical path for FILE, resolving symlinks when FILE exists."
  (etaf-doc-live-canonical-file file))

(defun etaf-md--session-text (session)
  "Return SESSION's current source text."
  (let ((source (plist-get session :source-buffer)))
    (cond ((buffer-live-p source)
           (with-current-buffer source
             (buffer-substring-no-properties (point-min) (point-max))))
          ((plist-get session :text))
          ((plist-get session :file)
           (let ((file (plist-get session :file)))
             (if (file-readable-p file) (etaf-md--read-source file) "")))
          (t ""))))

;;; ---------------------------------------------------------------------------
;;; Session creation & state
;;; ---------------------------------------------------------------------------

(cl-defun etaf-md-create (&key file text title theme flavor on-link on-media
                               (link-hover t) (heading-underline t))
  "Create a headless preview session and return it.
FILE names a markdown document to read; TEXT supplies the document directly.
TITLE overrides the document title; THEME selects a palette; FLAVOR selects
the dialect; ON-LINK and ON-MEDIA customize link/media activation; LINK-HOVER
and HEADING-UNDERLINE toggle link hover fills and heading underlines."
  (when (and on-link (not (functionp on-link)))
    (signal 'etaf-md-error
            (list (format "etaf-md-create: :on-link must be a function: %S" on-link))))
  (when (and on-media (not (functionp on-media)))
    (signal 'etaf-md-error
            (list (format "etaf-md-create: :on-media must be a function: %S" on-media))))
  (let* ((file (and file (etaf-md--canonical-file file)))
         (contents (cond (text text)
                         (file (etaf-md--read-source file))
                         (t (signal 'etaf-md-error
                                    '("etaf-md-create needs :file or :text")))))
         (decided (or flavor (etaf-md--document-flavor contents) etaf-md-flavor))
         (requested (or theme etaf-md-theme))
         (auto (memq requested '(auto native)))
         (palette (if auto (etaf-md-auto-theme) requested))
         (session (list :file file
                        :text (unless file contents)
                        :flavor decided
                        :features nil
                        :on-link on-link
                        :on-media on-media
                        :link-hover (and link-hover t)
                        :heading-underline (and heading-underline t)
                        :dir (if file (file-name-directory file) default-directory)
                        :document (etaf-ref nil :name 'etaf-md-document)
                        :page-structure (etaf-ref nil :name 'etaf-md-page-structure)
                        :appearance-rev (etaf-ref 0 :name 'etaf-md-appearance-rev)
                        :entries nil :leading-blanks 0 :parsed nil
                        :provisional-fence-span nil :dirty-span nil
                        :live-tick nil :live-text nil :source-buffer nil
                        :follow-scroll nil :follow-scroll-marker nil
                        :follow-scroll-line nil :resize-anchor nil
                        :last-canvas-width nil :fit-cols nil
                        :fit-pixel-width nil :fit-char-width nil
                        :asset-timer nil
                        :assets (make-hash-table :test #'equal)
                        :assets-pending (make-hash-table :test #'equal)
                        :annotations nil
                        :reveal-spoilers (etaf-ref nil :name 'etaf-md-reveal-spoilers)
                        :toc-open (etaf-ref nil :name 'etaf-md-toc-open)
                        :toc-active (etaf-ref 0 :name 'etaf-md-toc-active)
                        :toc-buffer nil
                        :lightbox (etaf-ref nil :name 'etaf-md-lightbox)
                        :link-preview (etaf-ref nil :name 'etaf-md-link-preview)
                        :typeset-pending nil :image-refresh-pending nil
                        :hero-cache nil :footnotes-cache nil
                        :block-refs (make-hash-table :test #'eq)
                        :block-states (make-hash-table :test #'eq)
                        :block-state (etaf-ref nil :name 'etaf-md-block-state)
                        :footnote-origins (make-hash-table :test #'equal)
                        :base-env-cache nil :env-cache nil
                        :title (etaf-ref (or title
                                             (and file (file-name-nondirectory file))
                                             "Markdown")
                                         :name 'etaf-md-title)
                        :theme (etaf-ref palette :name 'etaf-md-theme)
                        :theme-source (etaf-ref (if auto 'frame 'palette)
                                                :name 'etaf-md-theme-source)
                        :theme-mode (etaf-ref requested :name 'etaf-md-theme-mode)
                        :width (etaf-ref (etaf-md--clamp-width 92) :name 'etaf-md-width)
                        :width-locked (etaf-ref nil :name 'etaf-md-width-locked)
                        :viewport-width (etaf-ref nil :name 'etaf-md-viewport-width)
                        :error (etaf-ref nil :name 'etaf-md-error-text)
                        :buffer nil
                        :video-active (etaf-ref nil :name 'etaf-md-video-active)
                        :video-handles (make-hash-table :test #'equal))))
    (etaf-md--install session contents title)
    session))

(defun etaf-md--video-card (session url occurrence)
  "Return `(KEY . HANDLE)' for URL's OCCURRENCE in SESSION."
  (let* ((table (plist-get session :video-handles))
         (key (list url occurrence))
         (handle (or (and (hash-table-p table) (gethash key table))
                     (let ((new (make-symbol "etaf-md-video")))
                       (when (hash-table-p table) (puthash key new table))
                       new))))
    (cons key handle)))

(defun etaf-md-state (session)
  "Return SESSION's state as a detached plist snapshot."
  (let ((document (etaf-md--read session :document)))
    (list :file (plist-get session :file)
          :title (etaf-md--read session :title)
          :dir (plist-get session :dir)
          :flavor (plist-get session :flavor)
          :theme (etaf-md--read session :theme)
          :background (when (eq (etaf-md--read session :theme-source) 'palette)
                        'palette)
          :width (etaf-md--read session :width)
          :outline (copy-tree (plist-get document :outline))
          :error (etaf-md--read session :error)
          :blocks (cl-count-if (lambda (entry)
                                 (not (eq (plist-get (plist-get entry :block) :type)
                                          'blank)))
                               (plist-get document :children))
          :footnotes (mapcar (lambda (fn) (plist-get fn :label))
                             (plist-get document :footnotes))
          :video-active (not (null (etaf-md--read session :video-active)))
          :lightbox (when-let* ((lb (etaf-md--read session :lightbox)))
                      (list :index (plist-get lb :index)
                            :count (length (plist-get lb :items)))))))

;;; ---------------------------------------------------------------------------
;;; Publishing, async assets, theme & width
;;; ---------------------------------------------------------------------------

(defun etaf-md--cancel-asset-timer (session)
  "Cancel any pending debounced async asset timer on SESSION."
  (when-let* ((timer (plist-get session :asset-timer)))
    (when (timerp timer) (cancel-timer timer))
    (plist-put session :asset-timer nil)))

(defun etaf-md--run-async-assets (session)
  "Request missing diagrams, QR codes, workspace assets and remote images."
  (when (fboundp 'etaf-md-typeset-request) (etaf-md-typeset-request session))
  (when (fboundp 'etaf-md-qrcode-request) (etaf-md-qrcode-request session))
  (when (fboundp 'etaf-md-assets-request) (etaf-md-assets-request session))
  (when (and (buffer-live-p (plist-get session :buffer))
             (fboundp 'etaf-md-cache-request-images))
    (etaf-md-cache-request-images session)))

(defun etaf-md--schedule-async-assets (session &optional live-p)
  "Schedule external asset generation for SESSION."
  (etaf-md--cancel-asset-timer session)
  (if live-p
      (plist-put session :asset-timer
                 (run-with-idle-timer
                  0.25 nil
                  (lambda ()
                    (plist-put session :asset-timer nil)
                    (when (buffer-live-p (plist-get session :buffer))
                      (etaf-md--run-async-assets session)))))
    (when (fboundp 'etaf-md-typeset-request) (etaf-md-typeset-request session))
    (when (fboundp 'etaf-md-qrcode-request) (etaf-md-qrcode-request session))
    (when (fboundp 'etaf-md-assets-request) (etaf-md-assets-request session))
    (when (and (buffer-live-p (plist-get session :buffer))
               (fboundp 'etaf-md-cache-request-images))
      (plist-put session :asset-timer
                 (run-with-timer
                  0.05 nil
                  (lambda ()
                    (plist-put session :asset-timer nil)
                    (when (buffer-live-p (plist-get session :buffer))
                      (etaf-md-cache-request-images session))))))))

(defun etaf-md--install (session contents &optional title dirty-span live-p)
  "Parse CONTENTS and publish it as SESSION's document; return the document."
  (let (document)
    (etaf-batch
      (pcase-let* ((`(,parsed . ,splice-info)
                    (etaf-md--parse-changed session contents dirty-span live-p))
                   (pub (etaf-md--publish-entries
                         session parsed contents splice-info))
                   (entries (nth 0 pub))
                   (leading (nth 1 pub))
                   (views-changed (nth 2 pub))
                   (doc (plist-put (copy-sequence parsed) :children entries))
                   (old-struct (etaf-md--read session :page-structure))
                   (meta (plist-get doc :meta))
                   (meta-spans (plist-get doc :meta-spans))
                   (footnotes (plist-get doc :footnotes))
                   (struct-changed
                    (or (null old-struct)
                        views-changed
                        (not (eql leading (plist-get old-struct :leading)))
                        (not (equal meta (plist-get old-struct :meta)))
                        (not (equal meta-spans (plist-get old-struct :meta-spans)))
                        (not (equal footnotes (plist-get old-struct :footnotes))))))
        (setq document doc)
        (plist-put session :entries entries)
        (plist-put session :leading-blanks leading)
        (plist-put session :features (plist-get doc :features))
        (plist-put session :annotations (plist-get doc :annotations))
        (when views-changed
          (plist-put session :block-refs (etaf-md--block-ref-table entries)))
        (etaf-set-value (etaf-md--ref session :document) doc)
        (when struct-changed
          (etaf-set-value (etaf-md--ref session :page-structure)
                          (list :meta meta
                                :meta-spans meta-spans
                                :leading leading
                                :items (mapcar (lambda (e)
                                                 (list (plist-get e :slot)
                                                       (plist-get e :wide-p)
                                                       (plist-get e :view)))
                                               entries)
                                :views (mapcar (lambda (e) (plist-get e :view)) entries)
                                :footnotes footnotes)))
        (etaf-md--write session :title
                        (or title
                            (plist-get doc :title)
                            (and (plist-get session :file)
                                 (file-name-nondirectory (plist-get session :file)))
                            "Markdown"))
        (etaf-md--write session :error nil)))
    (etaf-md--schedule-async-assets session live-p)
    document))

(defun etaf-md--publish (session contents &optional dirty-span live-p)
  "Publish CONTENTS as SESSION's document and return SESSION."
  (etaf-md--install session contents nil dirty-span live-p)
  session)

(defun etaf-md-refresh (session)
  "Re-read and re-parse SESSION's document; return SESSION."
  (let* ((file (plist-get session :file))
         (text (if file (etaf-md--read-source file)
                 (or (plist-get session :text) ""))))
    (etaf-md--publish session text)
    (plist-put session :live-text text)
    session))

(defun etaf-md--refresh-block-assets (session)
  "Re-attach newly arrived pictures, QR codes or cached images in place."
  (when (buffer-live-p (plist-get session :buffer))
    (let ((env (etaf-md--env session))
          (entries (plist-get session :entries))
          (changed nil))
      (etaf-batch
        (dolist (entry entries)
          (let* ((old-block (plist-get entry :block))
                 (new-block (etaf-md--attach-block-assets old-block env session)))
            (unless (and (equal (plist-get old-block :picture)
                                (plist-get new-block :picture))
                         (equal (plist-get old-block :qr)
                                (plist-get new-block :qr))
                         (equal (plist-get old-block :asset-data)
                                (plist-get new-block :asset-data))
                         (equal (plist-get old-block :cached-images)
                                (plist-get new-block :cached-images))
                         (or (not (eq (plist-get old-block :type) 'container))
                             (equal (plist-get old-block :children)
                                    (plist-get new-block :children))))
              (plist-put entry :block new-block)
              (plist-put entry :render-begin (plist-get new-block :begin))
              (etaf-set-value (plist-get entry :cell) new-block)
              (setq changed t)))))
      changed)))

(defun etaf-md--republish (session)
  "Repaint SESSION for its current palette/appearance and request missing assets."
  (when (buffer-live-p (plist-get session :buffer))
    (let ((old-inputs (car (plist-get session :env-cache)))
          (new-inputs (etaf-md--env-inputs session)))
      (unless (equal old-inputs new-inputs)
        (etaf-set-value (etaf-md--ref session :appearance-rev)
                        (1+ (etaf-md--read session :appearance-rev))))
      (etaf-md--refresh-block-assets session)
      (etaf-md--schedule-async-assets session nil)))
  session)

(defun etaf-md-set-theme (session theme)
  "Show SESSION with palette THEME; return SESSION."
  (unless (or (memq theme '(auto native inherit))
              (assq theme etaf-md-themes)
              (assq theme (etaf-ui-theme-families)))
    (signal 'etaf-md-error
            (list (format "Unknown markdown preview theme: %S" theme))))
  (let ((face-p (memq theme '(auto native))))
    (etaf-batch
      (etaf-md--write session :theme-mode theme)
      (etaf-md--write session :theme
                      (if (eq theme 'auto) (etaf-md-auto-theme) theme))
      (etaf-md--write session :theme-source (if face-p 'frame 'palette))))
  (etaf-md--republish session)
  session)

(defun etaf-md-cycle-theme (&optional session)
  "Switch SESSION (or the current preview) to the next theme mode."
  (declare (completion etaf-md--preview-command-p))
  (interactive)
  (let* ((explicit-p (not (null session)))
         (session (or session
                      (and (fboundp 'etaf-md--current-session)
                           (etaf-md--current-session))
                      (user-error "Not an ETAF markdown preview buffer")))
         (modes (append (mapcar #'car etaf-md-themes) '(auto)))
         (current (etaf-md--read session :theme-mode))
         (tail (cdr (memq current modes)))
         (next (or (car tail) (car modes))))
    (etaf-md-set-theme session next)
    (unless explicit-p (message "Theme: %s" next))
    next))

(defun etaf-md--clamp-width (width)
  "Return WIDTH clamped to the supported reading measure."
  (max etaf-md-width-min (min etaf-md-width-max (round width))))

(defun etaf-md-adjust-width (session delta)
  "Widen SESSION's maximum reading measure by DELTA cells and return it."
  (let* ((current (etaf-md--read session :width))
         (effective (if (< delta 0)
                        (min current (car (etaf-md--page-widths session current)))
                      current))
         (raw (+ effective delta))
         (width (etaf-md--clamp-width raw)))
    (etaf-batch
      (cond
       ((< delta 0) (etaf-md--write session :width-locked t))
       ((and (> delta 0) (> raw etaf-md-width-max))
        (etaf-md--write session :width-locked nil)))
      (etaf-md--write session :width width))
    width))

;;; ---------------------------------------------------------------------------
;;; Rendering environment
;;; ---------------------------------------------------------------------------

(defun etaf-md--page-background (session)
  "Return the page background SESSION paints, or nil for none."
  (when (eq (etaf-md--read session :theme-source) 'palette)
    (etaf-md-color :bg (etaf-md--read session :theme))))

(defun etaf-md--display-frame (session)
  "Return the frame showing SESSION, or nil when it has no window."
  (let ((buffer (plist-get session :buffer)))
    (when (buffer-live-p buffer)
      (when-let* ((window (get-buffer-window buffer t)))
        (window-frame window)))))

(defun etaf-md--session-palette (session)
  "Return SESSION's resolved color palette alist."
  (let ((frame (etaf-md--display-frame session)))
    (if (eq (etaf-md--read session :theme-source) 'palette)
        (etaf-md--resolve-palette (etaf-md--read session :theme) frame)
      (etaf-md--resolve-palette 'auto frame))))

(defun etaf-md--frame-surface (frame)
  "Return FRAME's default foreground and background."
  (if frame
      (cons (face-attribute 'default :foreground frame)
            (face-attribute 'default :background frame))
    (cons (face-attribute 'default :foreground)
          (face-attribute 'default :background))))

(defun etaf-md--base-env-inputs (session)
  "Return the non-width inputs SESSION's base rendering environment depends on."
  (let* ((source (etaf-md--read session :theme-source))
         (face-derived (not (eq source 'palette)))
         (frame (etaf-md--display-frame session)))
    (list :theme (etaf-md--read session :theme)
          :source source
          :rev (etaf-md--read session :appearance-rev)
          :background (etaf-md--page-background session)
          :surface (and face-derived (etaf-md--frame-surface frame))
          :appearance (and face-derived (etaf-appearance))
          :dir (plist-get session :dir)
          :features (plist-get session :features)
          :annotations (plist-get session :annotations)
          :reveal-spoilers (etaf-md--read session :reveal-spoilers))))

(defun etaf-md--env-inputs (session)
  "Return the values SESSION's width-aware rendering environment is built from."
  (let* ((max-width (etaf-md--read session :width))
         (widths (etaf-md--page-widths session max-width)))
    (list :base (etaf-md--base-env-inputs session)
          :width (car widths)
          :figure-width (cdr widths)
          :width-locked (etaf-md--read session :width-locked))))

(defun etaf-md--build-base-env (session)
  "Build SESSION's width-free rendering environment from its appearance inputs."
  (list :session session
        :theme (etaf-md--read session :theme)
        :palette (etaf-md--session-palette session)
        :background (etaf-md--page-background session)
        :dir (plist-get session :dir)
        :features (plist-get session :features)
        :annotations (plist-get session :annotations)
        :reveal-spoilers (etaf-md--read session :reveal-spoilers)
        :open-url (lambda (url) (etaf-md--open-url session url))
        :open-link (lambda (url) (etaf-md--open-url session url))
        :open-wiki-link (lambda (target anchor label)
                          (etaf-md-assets-open-wiki-link session target anchor label))
        :open-symbol (lambda (name) (etaf-md-assets-open-symbol session name))
        :on-toggle-task (when etaf-md-interactive-checkbox
                          (lambda (block item idx)
                            (etaf-md-assets-toggle-task session block item idx)))
        :open-lightbox (lambda (path &optional caption kind loop-p start-position)
                         (etaf-md--open-lightbox
                          session path caption kind loop-p start-position))
        :link-hover (plist-get session :link-hover)
        :heading-underline (plist-get session :heading-underline)
        :open-media (lambda (kind path) (etaf-md--open-media session kind path))
        :open-file #'etaf-md--open-file
        :render-media #'etaf-md--render-media
        :alert-labels etaf-md--alert-labels
        :video-active-p (lambda (key) (equal key (etaf-md--read session :video-active)))
        :activate-video (lambda (key)
                          (etaf-set-value (etaf-md--ref session :video-active) key))
        :toggle-video (lambda (key)
                        (let ((ref (etaf-md--ref session :video-active)))
                          (etaf-set-value ref (if (equal key (etaf-value ref)) nil key))))
        :footnote-jump (lambda (label) (etaf-md--jump-footnote session label))
        :footnote-ref #'etaf-md--footnote-ref
        :footnote-back (lambda (label) (etaf-md--jump-footnote-back session label))
        :on-copy (lambda (_kind _text lines) (message "已复制 %d 行代码" lines))
        :render-code-block #'etaf-md--render-code-block
        :render-math #'etaf-md--render-math))

(defun etaf-md--base-env (session)
  "Return SESSION's cached width-free rendering environment."
  (let* ((inputs (etaf-md--base-env-inputs session))
         (cached (plist-get session :base-env-cache)))
    (if (equal (car cached) inputs)
        (cdr cached)
      (let ((env (etaf-md--build-base-env session)))
        (plist-put session :base-env-cache (cons inputs env))
        env))))

(defun etaf-md--build-env (session)
  "Build SESSION's width-aware rendering environment from its current inputs."
  (let* ((base (etaf-md--base-env session))
         (max-width (etaf-md--read session :width))
         (widths (etaf-md--page-widths session max-width)))
    (append (list :width (car widths)
                  :width-locked (etaf-md--read session :width-locked)
                  :figure-width (cdr widths))
            base)))

(defun etaf-md--env (session)
  "Return SESSION's rendering environment, reused until one of its inputs changes."
  (let* ((inputs (etaf-md--env-inputs session))
         (cached (plist-get session :env-cache)))
    (if (equal (car cached) inputs)
        (cdr cached)
      (let ((env (etaf-md--build-env session)))
        (plist-put session :env-cache (cons inputs env))
        env))))

(defun etaf-md--card-env (session env scope)
  "Return ENV with video card identities and per-slot block state for SCOPE."
  (let ((occurrences (make-hash-table :test #'equal))
        (copy (copy-sequence env)))
    (setq copy
          (plist-put copy :video-card
                     (lambda (url)
                       (etaf-md--video-card
                        session url
                        (list scope (cl-incf (gethash url occurrences 0)))))))
    (setq copy
          (plist-put copy :block-state
                     (lambda (key &optional default)
                       (let* ((ref (etaf-md--block-state-ref session scope))
                              (alist (and (etaf-ref-p ref) (etaf-value ref)))
                              (cell (and alist (assoc (cons scope key) alist))))
                         (if cell (cdr cell) default)))))
    (setq copy
          (plist-put copy :set-block-state
                     (lambda (key value)
                       (let ((ref (etaf-md--block-state-ref session scope)))
                         (when (etaf-ref-p ref)
                           (let* ((alist (copy-alist (etaf-value ref)))
                                  (full (cons scope key))
                                  (cell (assoc full alist)))
                             (if cell (setcdr cell value)
                               (push (cons full value) alist))
                             (etaf-set-value ref alist))))
                       value)))
    copy))

(provide 'etaf-md-model)
;;; etaf-md-model.el ends here
